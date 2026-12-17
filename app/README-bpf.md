# Bpf — eBPF 唯讀列舉（app/App/Bpf.lean，v0.7）

解析 `bpftool prog/map/link list` 輸出（純函數）+ 列舉 `/sys/fs/bpf`
pinned 物件（兩層）。唯讀：不載入、不修改任何 eBPF 程式。

```lean
import App.Bpf
#eval Bpf.collect >>= fun r => IO.println (Bpf.renderReport r)
-- 或命令列：Bpf.runBpfArgs args（--help）
```

- `parseProgs/parseMaps/parseLinks : String → Array _`：首行
  `<id>: <type> name <name> tag <tag>` 解析，縮排續行併入 raw。
- `collect : IO Report`：跑 bpftool 三種 list + listPinned；
  bpftool 未安裝/權限不足/bpffs 未掛載時 notes 誠實說明，陣列為空。
- 測試：`sh app/tests/run-bpf.sh`（合成樣本 9 項 + 實機探測冒煙）。
  本 VM 無 bpftool（apt 無此套件）且 /sys/fs/bpf 不存在，
  實機只驗證探測說明路徑；有 bpftool 的機器會直接列出真實物件。
