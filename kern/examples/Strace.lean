import Kern

/-! lean-strace：strace 子集獨立執行檔。
用法：lean-strace [-f] [-c] [-e trace=a,b] -- cmd [args...]
      lean-strace [-f] [-c] -p PID
父層接線：lakefile 加 kernShimO target + lean_exe «lean-strace»
  root := `Strace（examples/ 需另設 srcDir）或把本檔移至 tools/ 做
  `leanux strace` 子命令呼叫 Kern.traceCommand / traceAttach。 -/

def usage : IO Unit :=
  IO.eprintln "usage: lean-strace [-f] [-c] [-e trace=a,b] -- cmd [args...] | -p PID"

def main (args : List String) : IO UInt32 := do
  let mut opts : Kern.TraceOptions := {}
  let mut rest := args
  let mut attachPid : Option Int32 := none
  let mut parsing := true
  while parsing do
    match rest with
    | "-f" :: r => opts := { opts with followFork := true }; rest := r
    | "-c" :: r => opts := { opts with summaryOnly := true }; rest := r
    | "-e" :: spec :: r =>
      let names := (spec.replace "trace=" "").splitOn ","
      opts := { opts with filter := names }; rest := r
    | "-p" :: pid :: r =>
      attachPid := pid.toInt?.map (·.toInt32); rest := r
    | "--" :: r => rest := r; parsing := false
    | _ => parsing := false
  try
    let result ← match attachPid with
      | some pid => Kern.traceAttach pid opts
      | none =>
        if rest.isEmpty then usage; return 2
        Kern.traceCommand rest opts
    return result.exitCode.toUInt32
  catch e =>
    IO.eprintln s!"lean-strace: {e}"
    return 1
