import App.Bpf

/-! BpfCheck：bpftool 輸出合成樣本解析 + 實機探測冒煙（唯讀）。
    跑法：lake build App && lake env lean --run app/tests/BpfCheck.lean
    實機部分不要求 bpftool 存在：缺失/無權限時 notes 應誠實說明。 -/
open Bpf

private def contains (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

-- bpftool prog list 合成樣本（格式比照 bpftool 7.x）
private def progSample : String :=
  "123: sched_cls name tc_ingress tag 0123456789abcdef gpl\n" ++
  "\tloaded_at 2026-12-17T10:00:00+0800 uid 0\n" ++
  "\txlated 1024B jited 512B memlock 4096B map_ids 7,8\n" ++
  "\tpids systemd(1)\n" ++
  "124: kprobe name do_sys_open tag fedcba9876543210 gpl\n" ++
  "\tloaded_at 2026-12-17T10:01:00+0800 uid 0\n"

private def mapSample : String :=
  "7: hash name counters flags 0x0\n" ++
  "\tkey 4B value 8B max_entries 1024 memlock 8192B\n" ++
  "8: percpu_array name stats flags 0x0\n" ++
  "\tkey 4B value 16B max_entries 256 memlock 4096B\n"

private def linkSample : String :=
  "5: cgroup prog 123\n" ++
  "\tcgroup_id 42 attach_type cgroup_inet_egress\n" ++
  "6: raw_tracepoint prog 124\n"

def main : IO Unit := do
  let total ← IO.mkRef 0
  let passed ← IO.mkRef 0
  let check : String → Bool → IO Unit := fun name ok => do
    total.modify (· + 1)
    if ok then passed.modify (· + 1); IO.println s!"PASS {name}"
    else IO.println s!"FAIL {name}"
  -- 合成樣本解析
  let progs := parseProgs progSample
  check "parse progs count" (progs.size == 2)
  check "parse prog fields" (progs[0]!.id == 123 && progs[0]!.type == "sched_cls"
    && progs[0]!.name == "tc_ingress" && progs[0]!.tag == "0123456789abcdef")
  check "parse prog raw continuation" (contains progs[0]!.raw "map_ids 7,8")
  check "parse prog2" (progs[1]!.id == 124 && progs[1]!.type == "kprobe")
  let maps := parseMaps mapSample
  check "parse maps" (maps.size == 2 && maps[0]!.name == "counters"
    && maps[1]!.type == "percpu_array")
  let links := parseLinks linkSample
  check "parse links" (links.size == 2 && links[0]!.progId == some 123
    && links[1]!.type == "raw_tracepoint")
  check "parse empty" ((parseProgs "").isEmpty && (parseMaps "garbage\n").isEmpty)
  check "tokenValue" (tokenValue ["name", "x", "tag", "y"] "tag" == "y"
    && tokenValue ["name", "x"] "tag" == "")
  let rendered := renderReport { progs, maps, links, pinned := #["tc/globals"] }
  check "render report" (contains rendered "progs=2" && contains rendered "tc_ingress"
    && contains rendered "pinned tc/globals")
  -- 實機探測冒煙：不要求成功，但結果必須自洽（有資料或有說明）
  let report ← collect
  IO.println "---- real probe ----"
  IO.println (renderReport report)
  IO.println "--------------------"
  check "probe self-consistent"
    (!report.progs.isEmpty || !report.notes.isEmpty)
  let t ← total.get
  let p ← passed.get
  IO.println s!"{p}/{t} passed"
  if p != t then IO.Process.exit 1
