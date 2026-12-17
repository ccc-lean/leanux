import Mon.Types
import Proc
import Net.Socket

/-!
# Mon.Collect — metrics 採集（leanux v1.9）

三個來源，全部收斂成 `Array Sample`：
1. `/proc` 本機：cpu/mem/load/net/disk/uptime（複用 Proc 層解析，
   diskstats 為本模組純解析）。
2. Prometheus text exposition 解析（scrape 目標的 `/metrics` 回應），
   含 HELP/TYPE metadata、label 跳脫、科學記號、+Inf/NaN、可選時間戳。
3. HTTP scrape：`Net.tcpConnect` 明文 HTTP/1.1 GET（chunked 解碼純函數）。

純函數核心（parse*/samplesOf*/render*）可測；IO 只在 collect/scrape。
-/

namespace Mon

/-! ## Prometheus exposition 解析 -/

/-- exposition 解析結果：samples + HELP/TYPE metadata（依出現序）。 -/
structure Exposition where
  samples : Array Sample
  help : List (String × String)
  types : List (String × String)
deriving Repr, Inhabited

private def isMetricNameChar (c : Char) : Bool :=
  c.isAlphanum || c == '_' || c == ':'

private def isLabelNameChar (c : Char) : Bool :=
  c.isAlphanum || c == '_'

/-- 讀 label 值（`"` 之後到未跳脫 `"`），回 (值, 剩餘字元)。
    跳脫：`\\`、`\"`、`\n`；其他 `\x` 依 Prometheus 規格視為錯誤。 -/
private def parseLabelValue : List Char → Except String (String × List Char)
  | [] => .error "label 值未結束（缺 closing quote）"
  | '"' :: rest => .ok ("", rest)
  | '\\' :: c :: rest => do
      let (v, rest') ← parseLabelValue rest
      match c with
      | '\\' => .ok ("\\" ++ v, rest')
      | '"' => .ok ("\"" ++ v, rest')
      | 'n' => .ok ("\n" ++ v, rest')
      | _ => .error s!"label 值非法跳脫 \\{c}"
  | c :: rest => do
      let (v, rest') ← parseLabelValue rest
      .ok (String.singleton c ++ v, rest')

/-- 讀 `{k="v",...}`（輸入以 `{` 開頭），回 (labels, `}` 後剩餘)。 -/
private partial def parseLabels (cs : List Char) :
    Except String (List (String × String) × List Char) := do
  match cs with
  | '{' :: rest =>
      let rec go (cs : List Char) (acc : List (String × String)) :
          Except String (List (String × String) × List Char) := do
        let cs := cs.dropWhile (· == ' ')
        match cs with
        | '}' :: rest => .ok (acc.reverse, rest)
        | _ =>
            let (name, cs) := cs.span isLabelNameChar
            if name.isEmpty then .error "label 名為空"
            let cs := cs.dropWhile (· == ' ')
            match cs with
            | '=' :: cs =>
                let cs := cs.dropWhile (· == ' ')
                match cs with
                | '"' :: cs => do
                    let (value, cs) ← parseLabelValue cs
                    let cs := cs.dropWhile (· == ' ')
                    match cs with
                    | ',' :: cs => go cs ((String.ofList name, value) :: acc)
                    | '}' :: rest => .ok (((String.ofList name, value) :: acc).reverse, rest)
                    | _ => .error "label 後預期 , 或 }"
                | _ => .error "label 值預期 \""
            | _ => .error "label 後預期 ="
      go rest []
  | _ => .error "預期 {"

/-- 解析一行 sample：`name{labels} value [tsMs]` 或 `name value [tsMs]`。
    無時間戳時用 defaultTsMs。 -/
private def parseSampleLine (line : String) (defaultTsMs : Nat) :
    Except String Sample := do
  let cs := line.toList
  let (name, cs) := cs.span isMetricNameChar
  if name.isEmpty then .error "metric 名為空"
  let (labels, cs) ← match cs with
    | '{' :: _ => parseLabels cs
    | _ => .ok ([], cs)
  let rest := String.ofList cs
  match Proc.fields rest with
  | [v] => do
      let value ← (parseFloat? v).elim (.error s!"值解析失敗：{v}") .ok
      return { name := String.ofList name, labels, tsMs := defaultTsMs, value }
  | [v, ts] => do
      let value ← (parseFloat? v).elim (.error s!"值解析失敗：{v}") .ok
      let tsMs ← (ts.toNat?).elim (.error s!"時間戳解析失敗：{ts}") .ok
      return { name := String.ofList name, labels, tsMs, value }
  | _ => .error s!"sample 行格式不合：{line}"

/-- 解析 Prometheus text exposition 全文。`# HELP`/`# TYPE` 收 metadata，
    其他註解與空行略過；任一 sample 行格式錯誤整體 error（附行號）。 -/
def parseExposition (content : String) (defaultTsMs : Nat) :
    Except String Exposition := do
  let mut samples : Array Sample := #[]
  let mut help : List (String × String) := []
  let mut types : List (String × String) := []
  let mut lineNo := 0
  for line in content.splitOn "\n" do
    lineNo := lineNo + 1
    let line := if line.endsWith "\r"
                then String.ofList line.toList.dropLast else line
    let trimmed := Proc.trimWs line
    if trimmed.isEmpty then pure ()
    else if trimmed.startsWith "# HELP " then
      match Proc.fields (trimmed.drop 7).toString with
      | name :: _ =>
          let text := Proc.trimWs ((trimmed.drop (7 + name.length)).toString)
          help := help ++ [(name, text)]
      | [] => pure ()
    else if trimmed.startsWith "# TYPE " then
      match Proc.fields (trimmed.drop 7).toString with
      | [name, ty] => types := types ++ [(name, ty)]
      | _ => pure ()
    else if trimmed.startsWith "#" then pure ()
    else
      match parseSampleLine trimmed defaultTsMs with
      | .ok s => samples := samples.push s
      | .error e => throw s!"第 {lineNo} 行：{e}"
  return { samples, help, types }

/-- Float 渲染（exposition 用）：整數值不帶小數點，Inf/NaN 用 Prometheus 拼法。 -/
def renderFloat (v : Float) : String :=
  if v.isNaN then "NaN"
  else if v.isInf then if v > 0 then "+Inf" else "-Inf"
  else
    let s := toString v
    if s.endsWith ".000000" then String.ofList (s.toList.take (s.length - 7))
    else s

/-- 把 samples 渲染回 exposition 文字（dashboard /metrics 再匯出用）。
    注意：Float 以 6 位小數渲染，roundtrip 不保證 bit 精確。 -/
def renderExposition (samples : Array Sample) : String :=
  String.intercalate "\n" (samples.toList.map (fun s =>
    s.seriesKey ++ " " ++ renderFloat s.value ++ " " ++ toString s.tsMs)) ++
    (if samples.isEmpty then "" else "\n")

/-! ## /proc/diskstats（Proc 層未涵蓋，本模組純解析） -/

/-- 單一磁碟統計（/proc/diskstats 一行；sectors 為 512B 單位）。 -/
structure DiskStats where
  name : String
  readsCompleted : Nat
  sectorsRead : Nat
  readMs : Nat
  writesCompleted : Nat
  sectorsWritten : Nat
  writeMs : Nat
  ioInProgress : Nat
  ioMs : Nat
deriving Repr, Inhabited

/-- 解析 /proc/diskstats：`major minor name` + 至少 11 個數字欄位。
    格式不合的行略過；一行都沒有時 error。 -/
def parseDiskstats (content : String) : Except String (Array DiskStats) := do
  let mut result : Array DiskStats := #[]
  for line in Proc.lines content do
    match Proc.fields line with
    | _major :: _minor :: name :: rest =>
        if let some ns := Proc.parseNatList rest then
          if ns.length ≥ 11 then
            let nth (i : Nat) : Nat := ns.getD i 0
            result := result.push
              { name, readsCompleted := nth 0, sectorsRead := nth 2,
                readMs := nth 3, writesCompleted := nth 4,
                sectorsWritten := nth 6, writeMs := nth 7,
                ioInProgress := nth 8, ioMs := nth 9 }
    | _ => pure ()
  if result.isEmpty then .error "無 diskstats 資料行" else .ok result

/-! ## /proc → Sample（純函數；ts 由呼叫端給） -/

/-- USER_HZ：/proc/stat tick 換秒的除數（x86_64/arm64 幾乎都是 100）。 -/
def userHz : Float := 100.0

private def mk (name : String) (labels : List (String × String))
    (tsMs : Nat) (value : Float) : Sample :=
  { name, labels, tsMs, value }

/-- CPU 時間 counter（秒），label cpu=total/0/1...、mode=user/system/... -/
def samplesOfStat (st : Proc.Stat) (tsMs : Nat) : Array Sample := Id.run do
  let mut acc : Array Sample := #[]
  let modes (c : Proc.CpuTimes) : List (String × Nat) :=
    [("user", c.user), ("nice", c.nice), ("system", c.system),
     ("idle", c.idle), ("iowait", c.iowait), ("irq", c.irq),
     ("softirq", c.softirq), ("steal", c.steal)]
  for (mode, ticks) in modes st.total do
    acc := acc.push (mk "node_cpu_seconds_total"
      [("cpu", "total"), ("mode", mode)] tsMs (ticks.toFloat / userHz))
  let mut i := 0
  for c in st.perCpu do
    for (mode, ticks) in modes c do
      acc := acc.push (mk "node_cpu_seconds_total"
        [("cpu", toString i), ("mode", mode)] tsMs (ticks.toFloat / userHz))
    i := i + 1
  acc := acc.push (mk "node_context_switches_total" [] tsMs st.ctxt.toFloat)
  acc := acc.push (mk "node_processes_total" [] tsMs st.processes.toFloat)
  acc := acc.push (mk "node_procs_running" [] tsMs st.procsRunning.toFloat)
  acc := acc.push (mk "node_procs_blocked" [] tsMs st.procsBlocked.toFloat)
  return acc

/-- 記憶體 gauge（bytes）。 -/
def samplesOfMeminfo (m : Proc.Meminfo) (tsMs : Nat) : Array Sample :=
  #[ mk "node_memory_MemTotal_bytes" [] tsMs m.memTotal.toFloat,
     mk "node_memory_MemFree_bytes" [] tsMs m.memFree.toFloat,
     mk "node_memory_MemAvailable_bytes" [] tsMs m.memAvailable.toFloat,
     mk "node_memory_Buffers_bytes" [] tsMs m.buffers.toFloat,
     mk "node_memory_Cached_bytes" [] tsMs m.cached.toFloat,
     mk "node_memory_SwapTotal_bytes" [] tsMs m.swapTotal.toFloat,
     mk "node_memory_SwapFree_bytes" [] tsMs m.swapFree.toFloat,
     mk "node_memory_used_ratio" [] tsMs m.usageRatio ]

/-- load average gauge。 -/
def samplesOfLoadAvg (l : Proc.LoadAvg) (tsMs : Nat) : Array Sample :=
  #[ mk "node_load1" [] tsMs l.one,
     mk "node_load5" [] tsMs l.five,
     mk "node_load15" [] tsMs l.fifteen,
     mk "node_threads_running" [] tsMs l.running.toFloat,
     mk "node_threads_total" [] tsMs l.total.toFloat ]

/-- 網路介面 counter（bytes/packets/errors/drops），label device。 -/
def samplesOfNetDev (ifaces : Array Proc.IfaceStats) (tsMs : Nat) :
    Array Sample := Id.run do
  let mut acc : Array Sample := #[]
  for i in ifaces do
    let dev := [("device", i.name)]
    acc := acc.push (mk "node_network_receive_bytes_total" dev tsMs i.rxBytes.toFloat)
    acc := acc.push (mk "node_network_transmit_bytes_total" dev tsMs i.txBytes.toFloat)
    acc := acc.push (mk "node_network_receive_packets_total" dev tsMs i.rxPackets.toFloat)
    acc := acc.push (mk "node_network_transmit_packets_total" dev tsMs i.txPackets.toFloat)
    acc := acc.push (mk "node_network_receive_errs_total" dev tsMs i.rxErrs.toFloat)
    acc := acc.push (mk "node_network_transmit_errs_total" dev tsMs i.txErrs.toFloat)
    acc := acc.push (mk "node_network_receive_drop_total" dev tsMs i.rxDrop.toFloat)
    acc := acc.push (mk "node_network_transmit_drop_total" dev tsMs i.txDrop.toFloat)
  return acc

/-- 磁碟 counter，label device；sectors 換 bytes（×512）。 -/
def samplesOfDiskstats (disks : Array DiskStats) (tsMs : Nat) :
    Array Sample := Id.run do
  let mut acc : Array Sample := #[]
  for d in disks do
    let dev := [("device", d.name)]
    acc := acc.push (mk "node_disk_reads_completed_total" dev tsMs d.readsCompleted.toFloat)
    acc := acc.push (mk "node_disk_writes_completed_total" dev tsMs d.writesCompleted.toFloat)
    acc := acc.push (mk "node_disk_read_bytes_total" dev tsMs (d.sectorsRead * 512).toFloat)
    acc := acc.push (mk "node_disk_written_bytes_total" dev tsMs (d.sectorsWritten * 512).toFloat)
    acc := acc.push (mk "node_disk_read_time_seconds_total" dev tsMs (d.readMs.toFloat / 1000.0))
    acc := acc.push (mk "node_disk_write_time_seconds_total" dev tsMs (d.writeMs.toFloat / 1000.0))
    acc := acc.push (mk "node_disk_io_now" dev tsMs d.ioInProgress.toFloat)
    acc := acc.push (mk "node_disk_io_time_seconds_total" dev tsMs (d.ioMs.toFloat / 1000.0))
  return acc

/-- 一次採集本機 /proc 全部（cpu/mem/load/net/disk/uptime）。
    diskstats 讀不到時略過該組（不整體失敗）。 -/
def collectProc (tsMs : Nat) : IO (Array Sample) := do
  let stat ← Proc.readStat
  let mem ← Proc.readMeminfo
  let load ← Proc.readLoadAvg
  let net ← Proc.readNetDev
  let up ← Proc.readUptime
  let disks ← try
      let content ← IO.FS.readFile "/proc/diskstats"
      pure ((parseDiskstats content).toOption.getD #[])
    catch _ => pure #[]
  return samplesOfStat stat tsMs ++ samplesOfMeminfo mem tsMs ++
    samplesOfLoadAvg load tsMs ++ samplesOfNetDev net tsMs ++
    samplesOfDiskstats disks tsMs ++
    #[mk "node_uptime_seconds" [] tsMs up.upSeconds,
      mk "node_boot_time_seconds" [] tsMs stat.btime.toFloat]

/-! ## HTTP scrape -/

/-- 一個 scrape 目標。labels 會貼到每筆 sample（覆寫同 key）。 -/
structure ScrapeTarget where
  job : String
  host : String
  port : Nat
  path : String := "/metrics"
  labels : List (String × String) := []
deriving Repr, Inhabited

/-- chunked transfer 解碼（純函數）。格式錯誤回 none。 -/
partial def dechunk (body : String) : Option String :=
  go body ""
where
  go (rest acc : String) : Option String := do
    let sizeLineRaw ← (rest.splitOn "\n").head?
    let sizeLine := Proc.trimWs sizeLineRaw
    let size ← parseHex? (sizeLine.splitOn ";" |>.head?.getD "")
    let after := (rest.drop (sizeLineRaw.length + 1)).toString
    if size == 0 then some acc
    else if after.length < size then none
    else
      let chunk := String.ofList (after.toList.take size)
      let rest' := (after.drop size).toString
      let rest' := if rest'.startsWith "\r\n" then (rest'.drop 2).toString
                   else if rest'.startsWith "\n" then (rest'.drop 1).toString
                   else rest'
      go rest' (acc ++ chunk)
  parseHex? (s : String) : Option Nat :=
    if s.isEmpty then none
    else s.toList.foldl (fun acc c =>
      acc.bind (fun n =>
        let d := if c.isDigit then some (c.toNat - '0'.toNat)
                 else if 'a' ≤ c && c ≤ 'f' then some (c.toNat - 'a'.toNat + 10)
                 else if 'A' ≤ c && c ≤ 'F' then some (c.toNat - 'A'.toNat + 10)
                 else none
        d.map (fun d => n * 16 + d))) (some 0)

/-- 解析 HTTP 回應（純函數）：回 (status, body)。支援 Content-Length
    （body 取到 EOF 即可）與 chunked。 -/
def parseHttpResponse (raw : String) : Except String (Nat × String) := do
  let parts := raw.splitOn "\r\n\r\n"
  let (head, body) ← match parts with
    | h :: rest => .ok (h, String.intercalate "\r\n\r\n" rest)
    | [] => .error "空回應"
  let statusLine := (head.splitOn "\r\n").head?.getD ""
  let status ← match Proc.fields statusLine with
    | _proto :: code :: _ =>
        (code.toNat?).elim (.error s!"status 解析失敗：{statusLine}") .ok
    | _ => .error s!"status line 格式不合：{statusLine}"
  let chunked := (head.toLower.splitOn "transfer-encoding:").length > 1 &&
    (head.toLower.splitOn "chunked").length > 1
  if chunked then
    match dechunk body with
    | some b => .ok (status, b)
    | none => .error "chunked body 解碼失敗"
  else .ok (status, body)

/-- scrape 一個目標：明文 HTTP/1.1 GET → exposition 解析 →
    貼 job/instance label。非 200 或解析失敗回 error 字串（不擲例外，
    排程器可逐目標記錄 up=0）。 -/
def scrapeHttp (t : ScrapeTarget) (tsMs : Nat) :
    IO (Except String (Array Sample)) := do
  try
    let stream ← Net.tcpConnect t.host t.port
    let req := s!"GET {t.path} HTTP/1.1\r\nHost: {t.host}:{t.port}\r\n" ++
      "Accept: text/plain; version=0.0.4\r\nConnection: close\r\n\r\n"
    let _ ← stream.sendStr req
    let raw ← stream.recvAll
    stream.close
    match String.fromUTF8? raw with
    | none => return .error "回應非 UTF-8"
    | some text =>
        match parseHttpResponse text with
        | .error e => return .error e
        | .ok (status, body) =>
            if status != 200 then return .error s!"HTTP {status}"
            else match parseExposition body tsMs with
              | .error e => return .error e
              | .ok expo =>
                  let extra := [("job", t.job),
                    ("instance", s!"{t.host}:{t.port}")] ++ t.labels
                  return .ok (expo.samples.map (fun s =>
                    extra.foldl (fun s (k, v) => s.withLabel k v) s))
  catch e =>
    return .error (toString e)

end Mon
