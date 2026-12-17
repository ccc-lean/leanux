#!/bin/sh
# IpcCheck 執行方式（比照 sys/tests/run.sh）：編譯成執行檔再跑。
# 需連結 Ipc + Tools/Web/Fs（Oci 依賴）+ Net（epoll）+ Sys 的 IR C 碼
# 與 ipc/fs/net/sys shim。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
sh ipc/build.sh
sh fs/build.sh
sh net/build.sh
sh sys/build.sh
lake build Ipc Tools Web Fs
lake env lean -c ipc/build/IpcCheck.c ipc/tests/IpcCheck.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o ipc/build/ipccheck \
  ipc/build/IpcCheck.c \
  .lake/build/ir/Ipc.c .lake/build/ir/Ipc/*.c \
  .lake/build/ir/Tools.c .lake/build/ir/Tools/*.c \
  .lake/build/ir/Web.c .lake/build/ir/Web/*.c \
  .lake/build/ir/Fs.c .lake/build/ir/Fs/*.c \
  .lake/build/ir/Net.c .lake/build/ir/Net/*.c \
  .lake/build/ir/Sys.c .lake/build/ir/Sys/*.c \
  .lake/build/ir/Proc.c .lake/build/ir/Proc/*.c ipc/build/leanux_ipc_shim.o fs/build/leanux_fs_shim.o \
  net/build/leanux_net_shim.o \
  sys/build/leanux_sys_shim.o
./ipc/build/ipccheck
