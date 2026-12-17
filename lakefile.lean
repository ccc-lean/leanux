import Lake
open Lake DSL

/-- leanux：Lean 在 Linux 上的大總匯（系統層 + 工具 + 高效能 server）。
    Linux-only，刻意不做跨平台抽象。 -/
package leanux where
  version := v!"1.9.0"

@[default_target]
lean_lib Leanux

lean_lib Sys where srcDir := "sys"
lean_lib Proc where srcDir := "proc"
lean_lib Tools where srcDir := "tools"
lean_lib Net where srcDir := "net"
lean_lib Fs where srcDir := "fs"
lean_lib Srv where srcDir := "srv"
lean_lib Svc where srcDir := "svc"
lean_lib Pkg where srcDir := "pkg"
lean_lib Tty where srcDir := "tty"
lean_lib App where srcDir := "app"
lean_lib Web where srcDir := "web"
lean_lib Ipc where srcDir := "ipc"
lean_lib Data where srcDir := "data"
lean_lib Kern where srcDir := "kern"
lean_lib Proto where srcDir := "proto"
lean_lib Admin where srcDir := "admin"
lean_lib Mon where srcDir := "mon"

/-- Sys 的 C shim（syscall 薄層），比照 leanai packet/ffmpeg 先例。 -/
target sysShimO pkg : System.FilePath := do
  let src ← inputTextFile (pkg.dir / "sys" / "c" / "leanux_sys_shim.c")
  let obj := pkg.dir / "sys" / "build" / "leanux_sys_shim.o"
  buildFileAfterDep obj src fun _ => do
    let out ← IO.Process.output { cmd := "sh", args := #["sys/build.sh"], cwd := some pkg.dir }
    unless out.exitCode == 0 do
      error s!"sys/build.sh 失敗：\n{out.stderr}"

target netShimO pkg : System.FilePath := do
  let src ← inputTextFile (pkg.dir / "net" / "c" / "leanux_net_shim.c")
  let obj := pkg.dir / "net" / "build" / "leanux_net_shim.o"
  buildFileAfterDep obj src fun _ => do
    let out ← IO.Process.output { cmd := "sh", args := #["net/build.sh"], cwd := some pkg.dir }
    unless out.exitCode == 0 do error s!"net/build.sh 失敗：\n{out.stderr}"

target fsShimO pkg : System.FilePath := do
  let src ← inputTextFile (pkg.dir / "fs" / "c" / "leanux_fs_shim.c")
  let obj := pkg.dir / "fs" / "build" / "leanux_fs_shim.o"
  buildFileAfterDep obj src fun _ => do
    let out ← IO.Process.output { cmd := "sh", args := #["fs/build.sh"], cwd := some pkg.dir }
    unless out.exitCode == 0 do error s!"fs/build.sh 失敗：\n{out.stderr}"

target srvShimO pkg : System.FilePath := do
  let src ← inputTextFile (pkg.dir / "srv" / "c" / "leanux_srv_shim.c")
  let obj := pkg.dir / "srv" / "build" / "leanux_srv_shim.o"
  buildFileAfterDep obj src fun _ => do
    let out ← IO.Process.output { cmd := "sh", args := #["srv/build.sh"], cwd := some pkg.dir }
    unless out.exitCode == 0 do error s!"srv/build.sh 失敗：\n{out.stderr}"

target uringShimO pkg : System.FilePath := do
  let src ← inputTextFile (pkg.dir / "srv" / "c" / "leanux_uring_shim.c")
  let obj := pkg.dir / "srv" / "build" / "leanux_uring_shim.o"
  buildFileAfterDep obj src fun _ => do
    let out ← IO.Process.output { cmd := "sh", args := #["srv/build.sh"], cwd := some pkg.dir }
    unless out.exitCode == 0 do error s!"srv/build.sh 失敗：\n{out.stderr}"

target ttyShimO pkg : System.FilePath := do
  let src ← inputTextFile (pkg.dir / "tty" / "c" / "leanux_tty_shim.c")
  let obj := pkg.dir / "tty" / "build" / "leanux_tty_shim.o"
  buildFileAfterDep obj src fun _ => do
    let out ← IO.Process.output { cmd := "sh", args := #["tty/build.sh"], cwd := some pkg.dir }
    unless out.exitCode == 0 do error s!"tty/build.sh 失敗：\n{out.stderr}"

target shShimO pkg : System.FilePath := do
  let src ← inputTextFile (pkg.dir / "app" / "c" / "leanux_sh_shim.c")
  let obj := pkg.dir / "app" / "build" / "leanux_sh_shim.o"
  buildFileAfterDep obj src fun _ => do
    let out ← IO.Process.output { cmd := "sh", args := #["app/build-sh.sh"], cwd := some pkg.dir }
    unless out.exitCode == 0 do error s!"app/build-sh.sh 失敗：\n{out.stderr}"

target tlsShimO pkg : System.FilePath := do
  let src ← inputTextFile (pkg.dir / "srv" / "c" / "leanux_tls_shim.c")
  let obj := pkg.dir / "srv" / "build" / "leanux_tls_shim.o"
  buildFileAfterDep obj src fun _ => do
    let out ← IO.Process.output { cmd := "sh", args := #["srv/build-tls.sh"], cwd := some pkg.dir }
    unless out.exitCode == 0 do error s!"srv/build-tls.sh 失敗：\n{out.stderr}"

target sandboxShimO pkg : System.FilePath := do
  let src ← inputTextFile (pkg.dir / "svc" / "c" / "leanux_sandbox_shim.c")
  let obj := pkg.dir / "svc" / "build" / "leanux_sandbox_shim.o"
  buildFileAfterDep obj src fun _ => do
    let out ← IO.Process.output { cmd := "sh", args := #["svc/build-sandbox.sh"], cwd := some pkg.dir }
    unless out.exitCode == 0 do error s!"svc/build-sandbox.sh 失敗：\n{out.stderr}"

target ipcShimO pkg : System.FilePath := do
  let src ← inputTextFile (pkg.dir / "ipc" / "c" / "leanux_ipc_shim.c")
  let obj := pkg.dir / "ipc" / "build" / "leanux_ipc_shim.o"
  buildFileAfterDep obj src fun _ => do
    let out ← IO.Process.output { cmd := "sh", args := #["ipc/build.sh"], cwd := some pkg.dir }
    unless out.exitCode == 0 do error s!"ipc/build.sh 失敗：\n{out.stderr}"

target webShimO pkg : System.FilePath := do
  let src ← inputTextFile (pkg.dir / "web" / "c" / "leanux_web_shim.c")
  let obj := pkg.dir / "web" / "build" / "leanux_web_shim.o"
  buildFileAfterDep obj src fun _ => do
    let out ← IO.Process.output { cmd := "sh", args := #["web/build.sh"], cwd := some pkg.dir }
    unless out.exitCode == 0 do error s!"web/build.sh 失敗：\n{out.stderr}"

target sqliteShimO pkg : System.FilePath := do
  let src ← inputTextFile (pkg.dir / "data" / "c" / "leanux_sqlite_shim.c")
  let obj := pkg.dir / "data" / "build" / "leanux_sqlite_shim.o"
  buildFileAfterDep obj src fun _ => do
    let out ← IO.Process.output { cmd := "sh", args := #["data/build.sh"], cwd := some pkg.dir }
    unless out.exitCode == 0 do error s!"data/build.sh 失敗：\n{out.stderr}"

target pgTlsShimO pkg : System.FilePath := do
  let src ← inputTextFile (pkg.dir / "data" / "c" / "leanux_pg_tls_shim.c")
  let obj := pkg.dir / "data" / "build" / "leanux_pg_tls_shim.o"
  buildFileAfterDep obj src fun _ => do
    let out ← IO.Process.output { cmd := "sh", args := #["data/build.sh"], cwd := some pkg.dir }
    unless out.exitCode == 0 do error s!"data/build.sh 失敗：\n{out.stderr}"

target kernShimO pkg : System.FilePath := do
  let src ← inputTextFile (pkg.dir / "kern" / "c" / "leanux_kern_shim.c")
  let obj := pkg.dir / "kern" / "build" / "leanux_kern_shim.o"
  buildFileAfterDep obj src fun _ => do
    let out ← IO.Process.output { cmd := "sh", args := #["kern/build.sh"], cwd := some pkg.dir }
    unless out.exitCode == 0 do error s!"kern/build.sh 失敗：\n{out.stderr}"

target perfShimO pkg : System.FilePath := do
  let src ← inputTextFile (pkg.dir / "kern" / "c" / "leanux_perf_shim.c")
  let obj := pkg.dir / "kern" / "build" / "leanux_perf_shim.o"
  buildFileAfterDep obj src fun _ => do
    let out ← IO.Process.output { cmd := "sh", args := #["kern/build-perf.sh"], cwd := some pkg.dir }
    unless out.exitCode == 0 do error s!"kern/build-perf.sh 失敗：\n{out.stderr}"

target fuseShimO pkg : System.FilePath := do
  let src ← inputTextFile (pkg.dir / "kern" / "c" / "leanux_fuse_shim.c")
  let obj := pkg.dir / "kern" / "build" / "leanux_fuse_shim.o"
  buildFileAfterDep obj src fun _ => do
    let out ← IO.Process.output { cmd := "sh", args := #["kern/build-fuse.sh"], cwd := some pkg.dir }
    unless out.exitCode == 0 do error s!"kern/build-fuse.sh 失敗：\n{out.stderr}"

target protoShimO pkg : System.FilePath := do
  let src ← inputTextFile (pkg.dir / "proto" / "c" / "leanux_proto_shim.c")
  let obj := pkg.dir / "proto" / "build" / "leanux_proto_shim.o"
  buildFileAfterDep obj src fun _ => do
    let out ← IO.Process.output { cmd := "sh", args := #["proto/build.sh"], cwd := some pkg.dir }
    unless out.exitCode == 0 do error s!"proto/build.sh 失敗：\n{out.stderr}"

target bpfShimO pkg : System.FilePath := do
  let src ← inputTextFile (pkg.dir / "kern" / "c" / "leanux_bpf_shim.c")
  let obj := pkg.dir / "kern" / "build" / "leanux_bpf_shim.o"
  buildFileAfterDep obj src fun _ => do
    let out ← IO.Process.output { cmd := "sh", args := #["kern/build-bpf.sh"], cwd := some pkg.dir }
    unless out.exitCode == 0 do error s!"kern/build-bpf.sh 失敗：\n{out.stderr}"

/-- Linux 連結參數：Ubuntu 多架構目錄不在 Lean lld 預設搜尋路徑。 -/
def linuxLinkArgs : Array String :=
  #["-B/usr/lib/x86_64-linux-gnu/", "-L/usr/lib/x86_64-linux-gnu",
    "-L/usr/lib/aarch64-linux-gnu", "-lpthread", "-ldl", "-lm"]

/-- multi-call 工具執行檔（busybox 風格）：leanux <cat|wc|head|tail|ls|ps|free|df> ... -/
lean_exe leanux where
  root := `Main
  srcDir := "tools"
  moreLinkObjs := #[sysShimO, netShimO, fsShimO, srvShimO, uringShimO, ttyShimO, shShimO, tlsShimO, sandboxShimO, ipcShimO, webShimO, sqliteShimO, pgTlsShimO, kernShimO, perfShimO, fuseShimO, protoShimO, bpfShimO]
  moreLinkArgs := linuxLinkArgs ++ #["-lssl", "-lcrypto", "-lz", "-lsqlite3", "/usr/lib/x86_64-linux-gnu/libfuse3.so", "-Wl,--allow-shlib-undefined"]

lean_exe «lean-sh» where
  root := `App.Sh
  srcDir := "app"
  moreLinkObjs := #[shShimO]
  moreLinkArgs := linuxLinkArgs
