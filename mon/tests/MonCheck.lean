import Mon

/-! MonCheck：exposition/diskstats/Store 純函數測試 + 真 /proc 採集 +
    append-log roundtrip + HTTP scrape（需 MON_SCRAPE_PORT 環境變數，
    run.sh 起 python http server 供 /metrics；未設則跳過該項）。
    跑法：sh mon/tests/run.sh -/

open Mon

def approx (a b : Float) : Bool := (a - b).abs < 0.000001

def expoSample : String :=
  "# HELP http_requests_total Total requests\n" ++
  "# TYPE http_requests_total counter\n" ++
  "http_requests_total{method=\"get\",code=\"200\"} 1027 1700000000000\n" ++
  "http_requests_total{method=\"post\",code=\"500\"} 3\n" ++
  "# TYPE temperature gauge\n" ++
  "temperature{room=\"a\\\"b\\\\c\\nd\"} -4.5e1\n" ++
  "weird +Inf\n" ++
  "nan_metric NaN\n" ++
  "# 隨意註解\n" ++
  "\n" ++
  "plain 42\n"

def diskSample : String :=
  "   8       0 sda 100 0 8000 50 200 0 16000 80 0 90 130 0 0 0 0\n" ++
  "   8       1 sda1 10 0 800 5 20 0 1600 8 1 9 13\n" ++
  "bad line here\n"

def mkS (name : String) (ts : Nat) (v : Float)
    (labels : List (String × String) := []) : Sample :=
  { name, labels, tsMs := ts, value := v }

def pureChecks : List (String × Bool) :=
  -- parseFloat?
  [ ("parseFloat 整數", parseFloat? "42" == some 42.0),
    ("parseFloat 負小數", (parseFloat? "-4.5").map (approx · (-4.5)) == some true),
    ("parseFloat 科學記號", (parseFloat? "1.5e3").map (approx · 1500.0) == some true),
    ("parseFloat e-2", (parseFloat? "2.5E-2").map (approx · 0.025) == some true),
    ("parseFloat +Inf", (parseFloat? "+Inf").map (·.isInf) == some true),
    ("parseFloat NaN", (parseFloat? "NaN").map (·.isNaN) == some true),
    ("parseFloat 拒垃圾", parseFloat? "1.2.3" == none),
    ("parseFloat 拒空", parseFloat? "" == none),
    ("parseFloat 拒尾隨", parseFloat? "12x" == none),
    -- seriesKey
    ("seriesKey 無 label", (mkS "up" 0 1).seriesKey == "up"),
    ("seriesKey label 排序",
      (mkS "m" 0 1 [("b", "2"), ("a", "1")]).seriesKey == "m{a=\"1\",b=\"2\"}"),
    ("seriesKey 跳脫",
      (mkS "m" 0 1 [("a", "x\"y")]).seriesKey == "m{a=\"x\\\"y\"}"),
    -- exposition
    ("expo sample 數",
      (parseExposition expoSample 999).toOption.map (·.samples.size) == some 6),
    ("expo TYPE metadata",
      (parseExposition expoSample 999).toOption.map (·.types) ==
        some [("http_requests_total", "counter"), ("temperature", "gauge")]),
    ("expo HELP metadata",
      (parseExposition expoSample 999).toOption.map (·.help) ==
        some [("http_requests_total", "Total requests")]),
    ("expo 明確時間戳",
      ((parseExposition expoSample 999).toOption.bind
        (fun e => e.samples[0]?.map (·.tsMs))) == some 1700000000000),
    ("expo 預設時間戳",
      ((parseExposition expoSample 999).toOption.bind
        (fun e => e.samples[1]?.map (·.tsMs))) == some 999),
    ("expo label 跳脫還原",
      ((parseExposition expoSample 999).toOption.bind
        (fun e => e.samples[2]?.map (·.labels))) == some [("room", "a\"b\\c\nd")]),
    ("expo 科學記號值",
      (((parseExposition expoSample 999).toOption.bind
        (fun e => e.samples[2]?.map (·.value))).map (approx · (-45.0))) == some true),
    ("expo 壞行 error",
      (parseExposition "ok 1\nbad{label} 2\n" 0).toOption.isNone),
    ("expo 壞值 error",
      (parseExposition "m notanumber\n" 0).toOption.isNone),
    ("expo render→parse roundtrip",
      match parseExposition expoSample 999 with
      | .error _ => false
      | .ok e => match parseExposition (renderExposition e.samples) 0 with
          | .error _ => false
          | .ok e2 => e2.samples.size == e.samples.size &&
              (e2.samples.zip e.samples).all
                (fun (a, b) => a.seriesKey == b.seriesKey && a.tsMs == b.tsMs)),
    -- diskstats
    ("diskstats 解析數",
      (parseDiskstats diskSample).toOption.map (·.size) == some 2),
    ("diskstats sectorsRead",
      ((parseDiskstats diskSample).toOption.bind
        (fun ds => ds[0]?.map (·.sectorsRead))) == some 8000),
    ("diskstats 空 error", (parseDiskstats "junk\n").toOption.isNone),
    -- /proc samplesOf*（合成結構）
    ("samplesOfLoadAvg",
      (samplesOfLoadAvg { one := 1.5, five := 1.0, fifteen := 0.5,
                          running := 2, total := 100, lastPid := 7 } 1000).size == 5),
    -- Store insert/ring
    ("store insert+find",
      let st := (Store.empty).insert (mkS "up" 1000 1)
      (st.find? "up").map (·.points.size) == some 1),
    ("store 同 ts 覆寫",
      let st := ((Store.empty).insert (mkS "up" 1000 1)).insert (mkS "up" 1000 2)
      ((st.find? "up").bind (fun s => s.points[0]?.map (·.value))) == some 2.0),
    ("store 亂序插入排序",
      let st := ((Store.empty).insert (mkS "up" 3000 3)).insert (mkS "up" 1000 1)
      (st.find? "up").map (·.points.map (·.tsMs)) == some #[1000, 3000]),
    ("store ring cap 丟最舊",
      let st := (Store.empty 3).insertMany
        #[mkS "up" 1 1, mkS "up" 2 2, mkS "up" 3 3, mkS "up" 4 4, mkS "up" 5 5]
      (st.find? "up").map (·.points.map (·.tsMs)) == some #[3, 4, 5]),
    ("store label 順序不拘",
      let st := (Store.empty).insert (mkS "m" 1 1 [("b", "2"), ("a", "1")])
      (st.find? "m" [("a", "1"), ("b", "2")]).isSome),
    ("store metricNames",
      let st := (Store.empty).insertMany #[mkS "b" 1 1, mkS "a" 1 1, mkS "b" 2 2]
      st.metricNames == ["a", "b"]),
    ("store prune",
      let st := ((Store.empty).insertMany
        #[mkS "up" 1000 1, mkS "up" 5000 2, mkS "old" 100 1]).prune 2000
      st.totalPoints == 1 && (st.find? "old").isNone),
    -- 查詢
    ("queryRange 含端點",
      (queryRange #[⟨1000, 1⟩, ⟨2000, 2⟩, ⟨3000, 3⟩] 2000 3000).size == 2),
    ("avg?", (avg? #[⟨0, 1⟩, ⟨1, 2⟩, ⟨2, 3⟩]).map (approx · 2.0) == some true),
    ("avg? 空", (avg? #[]).isNone),
    ("max?/min?",
      max? #[⟨0, 1⟩, ⟨1, 9⟩, ⟨2, 3⟩] == some 9.0 &&
      min? #[⟨0, 1⟩, ⟨1, 9⟩, ⟨2, 3⟩] == some 1.0),
    ("rate? 基本",
      (rate? #[⟨0, 100⟩, ⟨10000, 200⟩]).map (approx · 10.0) == some true),
    ("rate? counter reset",
      -- 100→150 (+50)、reset 到 20 (+20)、20→70 (+50)；30 秒 → 4/s
      ((rate? #[⟨0, 100⟩, ⟨10000, 150⟩, ⟨20000, 20⟩, ⟨30000, 70⟩]).map
        (approx · 4.0)) == some true),
    ("rate? 單點 none", (rate? #[⟨0, 100⟩]).isNone),
    -- downsample
    ("downsample 1m bucket",
      let pts := #[⟨0, 1⟩, ⟨30000, 3⟩, ⟨60000, 10⟩, ⟨90000, 20⟩]
      let bs := downsample pts bucket1m
      bs.size == 2 && bs[0]!.count == 2 && approx bs[0]!.avg 2.0 &&
        bs[1]!.startMs == 60000 && approx bs[1]!.max 20.0 &&
        approx bs[1]!.last 20.0),
    ("downsample 空", (downsample #[] bucket5m).isEmpty),
    ("bucketStart 對齊", bucketStart bucket1h 3661000 == 3600000),
    -- log encode/decode
    ("log roundtrip 基本",
      ((decodeLogLine (encodeLogLine (mkS "up" 1234 1.5 [("job", "x")]))).map
        (fun s => s.name == "up" && s.tsMs == 1234 &&
          approx s.value 1.5 && s.labels == [("job", "x")])) == some true),
    ("log roundtrip 特殊字元",
      ((decodeLogLine (encodeLogLine (mkS "m" 1 2 [("a", "x;y=z\t%")]))).map
        (·.labels)) == some [("a", "x;y=z\t%")]),
    ("log roundtrip NaN bits",
      ((decodeLogLine (encodeLogLine (mkS "m" 1 (0.0 / 0.0)))).map
        (·.value.isNaN)) == some true),
    ("log 壞行 none", (decodeLogLine "not\ta\tvalid").isNone),
    -- HTTP 回應解析
    ("http parse 基本",
      (parseHttpResponse "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello").toOption
        == some (200, "hello")),
    ("http parse chunked",
      (parseHttpResponse
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n").toOption
        == some (200, "hello")),
    ("dechunk 壞格式", (dechunk "zz\r\nhello\r\n").isNone) ]

def main : IO Unit := do
  let mut pass := 0
  let mut fail := 0
  for (name, ok) in pureChecks do
    if ok then pass := pass + 1
    else
      fail := fail + 1
      IO.println s!"FAIL: {name}"
  -- 真 /proc 採集冒煙
  let ts ← nowEpochMs
  let samples ← collectProc ts
  let has (n : String) : Bool := samples.any (·.name == n)
  let ioChecks : List (String × Bool) :=
    [ ("collectProc 有 cpu", has "node_cpu_seconds_total"),
      ("collectProc 有 mem", has "node_memory_MemTotal_bytes"),
      ("collectProc 有 load", has "node_load1"),
      ("collectProc 有 net", has "node_network_receive_bytes_total"),
      ("collectProc 有 uptime", has "node_uptime_seconds"),
      ("nowEpochMs 合理（>2020）", ts > 1577836800000),
      ("collectProc 量級（>30 筆）", samples.size > 30) ]
  for (name, ok) in ioChecks do
    if ok then pass := pass + 1
    else
      fail := fail + 1
      IO.println s!"FAIL: {name}"
  IO.println s!"collectProc: {samples.size} samples @ {ts}"
  -- append-log roundtrip（暫存檔）
  let path := "/tmp/leanux_moncheck_" ++ toString ts ++ ".log"
  appendLog path samples
  appendLog path #[mkS "extra" ts 42]
  let (st, bad) ← loadLog path
  let logOk := bad == 0 && st.totalPoints == samples.size + 1 &&
    (st.find? "extra").isSome
  if logOk then pass := pass + 1
  else
    fail := fail + 1
    IO.println s!"FAIL: append-log roundtrip (bad={bad} points={st.totalPoints})"
  -- compact 依 retention
  let st2 ← compactLog path (ts + 1)
  if st2.totalPoints == 0 then pass := pass + 1
  else
    fail := fail + 1
    IO.println "FAIL: compactLog retention"
  IO.FS.removeFile path
  -- HTTP scrape（run.sh 提供）
  match ← IO.getEnv "MON_SCRAPE_PORT" with
  | some portStr =>
      let port := portStr.toNat?.getD 0
      match ← scrapeHttp { job := "test", host := "127.0.0.1", port } ts with
      | .ok scraped =>
          let ok := scraped.size == 2 &&
            scraped.all (fun s => s.labels.contains ("job", "test"))
          if ok then pass := pass + 1
          else
            fail := fail + 1
            IO.println s!"FAIL: scrape 內容（{scraped.size} 筆）"
      | .error e =>
          fail := fail + 1
          IO.println s!"FAIL: scrape error: {e}"
  | none => IO.println "（跳過 scrape：未設 MON_SCRAPE_PORT）"
  IO.println s!"MonCheck: {pass} PASS, {fail} FAIL"
  if fail > 0 then IO.Process.exit 1
