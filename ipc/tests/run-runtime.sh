#!/bin/sh
# RuntimeCheck 執行方式（比照 ipc/tests/run.sh）：編譯成執行檔再跑。
# 需連結 Ipc + Tools（tar/gzip/sha256）+ Web（Json）+ Fs + Net + Sys
# 的 IR C 碼與 ipc/fs/net/sys shim。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
sh ipc/build.sh
sh fs/build.sh
sh net/build.sh
sh sys/build.sh
lake build Ipc Tools Web Fs
mkdir -p ipc/build
lake env lean -c ipc/build/RuntimeCheck.c ipc/tests/RuntimeCheck.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o ipc/build/runtimecheck \
  ipc/build/RuntimeCheck.c \
  .lake/build/ir/Ipc.c .lake/build/ir/Ipc/*.c \
  .lake/build/ir/Tools.c .lake/build/ir/Tools/*.c \
  .lake/build/ir/Web.c .lake/build/ir/Web/*.c \
  .lake/build/ir/Fs.c .lake/build/ir/Fs/*.c \
  .lake/build/ir/Net.c .lake/build/ir/Net/*.c \
  .lake/build/ir/Sys.c .lake/build/ir/Sys/*.c \
  .lake/build/ir/Proc.c .lake/build/ir/Proc/*.c \
  ipc/build/leanux_ipc_shim.o fs/build/leanux_fs_shim.o \
  net/build/leanux_net_shim.o sys/build/leanux_sys_shim.o
./ipc/build/runtimecheck
