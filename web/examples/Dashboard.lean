import Web
import Proc

/-! # Dashboard — leanux 監控 dashboard（v1.9 part C）

Web app 範例：server-rendered HTML + inline SVG sparkline/長條圖，
資料直接來自 `Proc` 層讀 `/proc`（不依賴 mon/ 監控棧先建好；
mon/ 完成後可把取樣換成時序儲存查詢，API 形狀不變）。

- 背景取樣執行緒每秒取樣一次（CPU%/Mem%/load/網路速率），
  ring buffer 保留最近 120 筆（2 分鐘）供 sparkline。
- `GET /`：dashboard 頁面（meta refresh 2 秒 + JS 輪詢更新數字）。
- `GET /api/metrics`：JSON（當前值 + history 陣列 + top processes）。
- `GET /healthz`：`ok`。

用法：`dashboard [port]`（預設 8080）。建置/冒煙見
`web/examples/run-dashboard.sh`。lean-top 對應入口：
`leanux top --dashboard [port]` 印啟動指引（見 app/App/Top.lean）。
-/

namespace Dashboard

/-- 一次取樣（百分比 0–100、速率 bytes/s）。 -/
structure Sample where
  tsMs : Nat
  cpu : Float
  mem : Float
  load1 : Float
  rxRate : Float
  txRate : Float
deriving Repr, Inhabited

/-- 取樣狀態：歷史 ring + 上次原始計數（算差值用）。 -/
structure State where
  samples : Array Sample := #[]
  prevStat : Option Proc.Stat := none
  prevNet : Array Proc.IfaceStats := #[]
  prevMs : Nat := 0
deriving Inhabited

def maxSamples : Nat := 120
def sampleIntervalMs : UInt32 := 1000

/-! ## 純函數格式化/渲染（可單元測試） -/

/-- HTML 跳脫。 -/
def esc (s : String) : String := Id.run do
  let mut out := ""
  for c in s.toList do
    out := out ++ match c with
      | '&' => "&amp;" | '<' => "&lt;" | '>' => "&gt;"
      | '"' => "&quot;" | '\'' => "&#39;"
      | c => String.ofList [c]
  return out

/-- Float → 一位小數（負值夾 0）。 -/
def fmt1 (x : Float) : String :=
  let n := (max 0.0 x * 10.0).round.toUInt64.toNat
  s!"{n / 10}.{n % 10}"

/-- bytes → 人讀單位。 -/
def fmtBytes (b : Nat) : String :=
  if b < 1024 then s!"{b} B"
  else if b < 1024 * 1024 then s!"{fmt1 (b.toFloat / 1024.0)} KiB"
  else if b < 1024 * 1024 * 1024 then s!"{fmt1 (b.toFloat / 1048576.0)} MiB"
  else s!"{fmt1 (b.toFloat / 1073741824.0)} GiB"

/-- 秒 → `Xd Xh Xm`。 -/
def fmtUptime (sec : Float) : String :=
  let s := sec.toUInt64.toNat
  s!"{s / 86400}d {s % 86400 / 3600}h {s % 3600 / 60}m"

/-- sparkline SVG：values 舊→新，maxV 為縱軸上限（≤0 時自動取最大值）。 -/
def sparklineSvg (values : Array Float) (maxV : Float) (color : String)
    (w : Nat := 560) (h : Nat := 90) : String :=
  let autoMax := values.foldl max 0.0
  let top := if maxV > 0.0 then maxV else max 1.0 autoMax
  let n := values.size
  let pts := (List.range n).map fun i =>
    let v := values.getD i 0.0
    let x := if n ≤ 1 then 0.0 else i.toFloat * w.toFloat / (n - 1).toFloat
    let y := h.toFloat - 2.0 - (min top (max 0.0 v)) / top * (h.toFloat - 6.0)
    s!"{fmt1 x},{fmt1 y}"
  let line := String.intercalate " " pts
  s!"<svg viewBox=\"0 0 {w} {h}\" width=\"100%\" height=\"{h}\" preserveAspectRatio=\"none\" role=\"img\">"
    ++ s!"<polyline fill=\"none\" stroke=\"{color}\" stroke-width=\"2\" points=\"{line}\"/></svg>"

/-- per-CPU 長條圖 SVG（每核一列，百分比 0–100）。 -/
def cpuBarsSvg (percents : Array Float) : String :=
  let rowH := 18
  let h := max rowH (percents.size * rowH)
  let rows := (List.range percents.size).map fun i =>
    let p := min 100.0 (max 0.0 (percents.getD i 0.0))
    let y := i * rowH
    s!"<text x=\"0\" y=\"{y + 13}\" font-size=\"11\" fill=\"#888\">cpu{i}</text>"
      ++ s!"<rect x=\"44\" y=\"{y + 3}\" width=\"400\" height=\"11\" fill=\"#333\"/>"
      ++ s!"<rect x=\"44\" y=\"{y + 3}\" width=\"{fmt1 (p * 4.0)}\" height=\"11\" fill=\"#4caf7d\"/>"
      ++ s!"<text x=\"452\" y=\"{y + 13}\" font-size=\"11\" fill=\"#ccc\">{fmt1 p}%</text>"
  s!"<svg viewBox=\"0 0 520 {h}\" width=\"100%\" height=\"{h}\" role=\"img\">"
    ++ String.join rows ++ "</svg>"

/-! ## 取樣 -/

private def netTotals (ifs : Array Proc.IfaceStats) : Nat × Nat :=
  ifs.foldl (fun (rx, tx) i => (rx + i.rxBytes, tx + i.txBytes)) (0, 0)

/-- 取樣一次並推入 ring（首筆 CPU%/速率為 0，需兩筆才有差值）。 -/
def sampleOnce (ref : IO.Ref State) : IO Unit := do
  let stat ← Proc.readStat
  let mem ← Proc.readMeminfo
  let loadAvg ← Proc.readLoadAvg
  let net ← Proc.readNetDev
  let now ← IO.monoMsNow
  ref.modify fun st =>
    let cpu := match st.prevStat with
      | some prev => Proc.CpuTimes.usageBetween prev.total stat.total * 100.0
      | none => 0.0
    let dt := if st.prevMs == 0 || now ≤ st.prevMs then 0.0
              else (now - st.prevMs).toFloat / 1000.0
    let (rx, tx) := netTotals net
    let (prx, ptx) := netTotals st.prevNet
    let rate (cur prev : Nat) : Float :=
      if dt == 0.0 || cur < prev then 0.0 else (cur - prev).toFloat / dt
    let sample : Sample := { tsMs := now, cpu := cpu, mem := mem.usageRatio * 100.0, load1 := loadAvg.one, rxRate := rate rx prx, txRate := rate tx ptx }
    let samples := (st.samples.push sample)
    let samples := if samples.size > maxSamples
                   then samples.extract (samples.size - maxSamples) samples.size
                   else samples
    { samples, prevStat := some stat, prevNet := net, prevMs := now }

partial def samplerLoop (ref : IO.Ref State) : IO Unit := do
  try sampleOnce ref catch _ => pure ()
  IO.sleep sampleIntervalMs
  samplerLoop ref

/-! ## 快照（handler 用：當前 /proc + 歷史） -/

structure Snapshot where
  state : State
  stat : Proc.Stat
  mem : Proc.Meminfo
  load : Proc.LoadAvg
  uptime : Proc.Uptime
  net : Array Proc.IfaceStats
  procs : Array Proc.ProcessInfo
  cpuInfo : Proc.CpuInfo

def snapshot (ref : IO.Ref State) : IO Snapshot := do
  return { state := ← ref.get, stat := ← Proc.readStat,
           mem := ← Proc.readMeminfo, load := ← Proc.readLoadAvg,
           uptime := ← Proc.readUptime, net := ← Proc.readNetDev,
           procs := ← Proc.readAllProcesses, cpuInfo := ← Proc.readCpuInfo }

def lastSample (s : Snapshot) : Sample :=
  s.state.samples.back?.getD default

/-- per-CPU 使用率（與上次取樣差值；無上次回全 0）。 -/
def perCpuPercents (s : Snapshot) : Array Float :=
  match s.state.prevStat with
  | none => s.stat.perCpu.map fun _ => 0.0
  | some prev => (List.range s.stat.perCpu.size).toArray.map fun i =>
      match prev.perCpu[i]? with
      | some p => Proc.CpuTimes.usageBetween p (s.stat.perCpu.getD i p) * 100.0
      | none => 0.0

/-- 依 RSS 排序的 top N process。 -/
def topProcs (s : Snapshot) (n : Nat := 10) : Array Proc.ProcessInfo :=
  let sorted := s.procs.qsort fun a b =>
    (a.vmRssBytes.getD 0) > (b.vmRssBytes.getD 0)
  sorted.extract 0 (min n sorted.size)

/-! ## JSON API -/

private def jnum (x : Float) : Web.Json := .num (fmt1 x)
private def jnat (n : Nat) : Web.Json := .num (toString n)

def metricsJson (s : Snapshot) : Web.Json :=
  let last := lastSample s
  let hist (f : Sample → Float) : Web.Json :=
    .arr (s.state.samples.toList.map fun x => jnum (f x))
  .obj [
    ("cpuPercent", jnum last.cpu),
    ("perCpuPercent", .arr ((perCpuPercents s).toList.map jnum)),
    ("mem", .obj [("totalBytes", jnat s.mem.memTotal),
                   ("usedBytes", jnat s.mem.used),
                   ("availableBytes", jnat s.mem.memAvailable),
                   ("percent", jnum (s.mem.usageRatio * 100.0)),
                   ("swapTotalBytes", jnat s.mem.swapTotal),
                   ("swapFreeBytes", jnat s.mem.swapFree)]),
    ("load", .obj [("one", jnum s.load.one), ("five", jnum s.load.five),
                    ("fifteen", jnum s.load.fifteen),
                    ("running", jnat s.load.running), ("total", jnat s.load.total)]),
    ("uptimeSeconds", jnum s.uptime.upSeconds),
    ("procsRunning", jnat s.stat.procsRunning),
    ("procsBlocked", jnat s.stat.procsBlocked),
    ("processCount", jnat s.procs.size),
    ("cpuModel", .str s.cpuInfo.modelName),
    ("cores", jnat s.cpuInfo.cores),
    ("net", .arr (s.net.toList.map fun i => .obj [
      ("name", .str i.name), ("rxBytes", jnat i.rxBytes),
      ("txBytes", jnat i.txBytes), ("rxErrs", jnat i.rxErrs),
      ("txErrs", jnat i.txErrs)])),
    ("netRate", .obj [("rxBytesPerSec", jnum last.rxRate),
                       ("txBytesPerSec", jnum last.txRate)]),
    ("topProcesses", .arr ((topProcs s).toList.map fun p => .obj [
      ("pid", jnat p.pid), ("comm", .str p.comm),
      ("state", .str (String.ofList [p.state])),
      ("rssBytes", jnat (p.vmRssBytes.getD 0)),
      ("threads", jnat p.numThreads), ("command", .str p.command)])),
    ("history", .obj [("cpu", hist (·.cpu)), ("mem", hist (·.mem)),
                       ("load1", hist (·.load1)),
                       ("rxRate", hist (·.rxRate)), ("txRate", hist (·.txRate))]),
    ("sampleCount", jnat s.state.samples.size)
  ]

/-! ## HTML dashboard -/

def renderHtml (s : Snapshot) : String :=
  let last := lastSample s
  let hist (f : Sample → Float) : Array Float := s.state.samples.map f
  let netRows := String.join (s.net.toList.map fun i =>
    s!"<tr><td>{esc i.name}</td><td>{fmtBytes i.rxBytes}</td>"
      ++ s!"<td>{fmtBytes i.txBytes}</td><td>{i.rxErrs}</td><td>{i.txErrs}</td></tr>")
  let procRows := String.join ((topProcs s).toList.map fun p =>
    s!"<tr><td>{p.pid}</td><td>{esc p.comm}</td><td>{p.state}</td>"
      ++ s!"<td>{fmtBytes (p.vmRssBytes.getD 0)}</td><td>{p.numThreads}</td>"
      ++ s!"<td class=\"cmd\">{esc p.command}</td></tr>")
  "<!DOCTYPE html><html lang=\"zh-Hant\"><head><meta charset=\"utf-8\">"
  ++ "<meta http-equiv=\"refresh\" content=\"2\">"
  ++ "<title>leanux dashboard</title><style>"
  ++ "body{font-family:system-ui,sans-serif;background:#16181d;color:#e6e6e6;margin:2rem}"
  ++ ".cards{display:flex;gap:1rem;flex-wrap:wrap}"
  ++ ".card{background:#22252c;border-radius:8px;padding:1rem 1.2rem;min-width:150px}"
  ++ ".card b{font-size:1.6rem;display:block}.card span{color:#999;font-size:.85rem}"
  ++ "section{background:#22252c;border-radius:8px;padding:1rem 1.2rem;margin-top:1rem}"
  ++ "table{border-collapse:collapse;width:100%}td,th{padding:.3rem .6rem;text-align:left}"
  ++ ".cmd{color:#aaa;font-size:.85rem;word-break:break-all}h1{font-size:1.3rem}"
  ++ "</style></head><body>"
  ++ s!"<h1>leanux dashboard</h1><p>{esc s.cpuInfo.modelName} · {s.cpuInfo.cores} cores"
  ++ s!" · uptime {fmtUptime s.uptime.upSeconds} · {s.procs.size} processes"
  ++ s!" · 取樣 {s.state.samples.size} 筆（每秒）</p>"
  ++ "<div class=\"cards\">"
  ++ s!"<div class=\"card\"><span>CPU</span><b id=\"cpu\">{fmt1 last.cpu}%</b></div>"
  ++ s!"<div class=\"card\"><span>Memory</span><b id=\"mem\">{fmt1 (s.mem.usageRatio * 100.0)}%</b>"
  ++ s!"<span>{fmtBytes s.mem.used} / {fmtBytes s.mem.memTotal}</span></div>"
  ++ s!"<div class=\"card\"><span>Load 1/5/15</span><b id=\"load\">{fmt1 s.load.one}</b>"
  ++ s!"<span>{fmt1 s.load.five} / {fmt1 s.load.fifteen}</span></div>"
  ++ s!"<div class=\"card\"><span>Net rx/tx</span><b>{fmtBytes last.rxRate.toUInt64.toNat}/s</b>"
  ++ s!"<span>{fmtBytes last.txRate.toUInt64.toNat}/s tx</span></div>"
  ++ s!"<div class=\"card\"><span>Running/Blocked</span><b>{s.stat.procsRunning}/{s.stat.procsBlocked}</b></div>"
  ++ "</div>"
  ++ s!"<section><h2>CPU %</h2>{sparklineSvg (hist (·.cpu)) 100.0 "#4caf7d"}</section>"
  ++ s!"<section><h2>Memory %</h2>{sparklineSvg (hist (·.mem)) 100.0 "#5b8def"}</section>"
  ++ s!"<section><h2>Load (1m)</h2>{sparklineSvg (hist (·.load1)) 0.0 "#e0a458"}</section>"
  ++ s!"<section><h2>Per-CPU</h2>{cpuBarsSvg (perCpuPercents s)}</section>"
  ++ "<section><h2>Network</h2><table><tr><th>iface</th><th>rx</th><th>tx</th>"
  ++ s!"<th>rxErr</th><th>txErr</th></tr>{netRows}</table></section>"
  ++ "<section><h2>Top processes (RSS)</h2><table><tr><th>pid</th><th>comm</th>"
  ++ s!"<th>state</th><th>rss</th><th>threads</th><th>command</th></tr>{procRows}</table></section>"
  ++ "<p><a href=\"/api/metrics\" style=\"color:#5b8def\">/api/metrics</a></p>"
  ++ "<script>setInterval(async()=>{try{const m=await(await fetch('/api/metrics')).json();"
  ++ "document.getElementById('cpu').textContent=m.cpuPercent.toFixed(1)+'%';"
  ++ "document.getElementById('mem').textContent=m.mem.percent.toFixed(1)+'%';"
  ++ "document.getElementById('load').textContent=m.load.one.toFixed(1);}catch(e){}},1000);</script>"
  ++ "</body></html>"

/-- dashboard Web app（ref 為取樣狀態）。 -/
def app (ref : IO.Ref State) : Web.App := Web.router [
  Web.get "/" fun _ => do return Web.html (renderHtml (← snapshot ref)),
  Web.get "/api/metrics" fun _ => do return Web.json (metricsJson (← snapshot ref)),
  Web.get "/healthz" fun _ => return Web.text "ok"
]

end Dashboard

def main (args : List String) : IO Unit := do
  let port := (args.head?.bind (·.toNat?)).getD 8080
  let ref ← IO.mkRef ({} : Dashboard.State)
  Dashboard.sampleOnce ref
  let _ ← IO.asTask (prio := .dedicated) (Dashboard.samplerLoop ref)
  IO.println s!"leanux dashboard: http://127.0.0.1:{port}/ (api: /api/metrics)"
  Web.serve port (Dashboard.app ref)
