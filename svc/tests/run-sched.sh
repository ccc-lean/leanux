#!/bin/sh
# SchedCheck 執行方式：編譯連結（Svc.Sched 尚未進 Svc.lean 總入口，
# 父層整合後可改 lake build Svc；此處手動編 olean + 連結相依 IR/shim）。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
sh ipc/build.sh >/dev/null
sh net/build.sh >/dev/null
sh sys/build.sh >/dev/null 2>&1 || true
lake build Tools Ipc Sys >/dev/null
mkdir -p svc/build/Svc
LP="svc/build:.lake/build/lib/lean:$(lean --print-prefix)/lib/lean"
LEAN_PATH="$LP" lean -R svc \
  -o svc/build/Svc/Sched.olean -c svc/build/Svc/Sched.c svc/Svc/Sched.lean
LEAN_PATH="$LP" lean -c svc/build/SchedCheck.c svc/tests/SchedCheck.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o svc/build/schedcheck \
  svc/build/SchedCheck.c svc/build/Svc/Sched.c \
  .lake/build/ir/Tools/Script.c .lake/build/ir/Tools/Regex.c \
  .lake/build/ir/Tools/Extra.c \
  .lake/build/ir/Ipc/Event.c .lake/build/ir/Ipc/Shm.c \
  .lake/build/ir/Net/Epoll.c .lake/build/ir/Net/Socket.c \
  .lake/build/ir/Sys/Process.c .lake/build/ir/Sys/Signal.c \
  ipc/build/leanux_ipc_shim.o net/build/leanux_net_shim.o \
  sys/build/leanux_sys_shim.o
./svc/build/schedcheck
