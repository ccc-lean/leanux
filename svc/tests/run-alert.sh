#!/bin/sh
# AlertCheck 執行方式：編譯連結（Svc.Alert import Net.Socket/Sys.Process，
# 需 net/sys shim；父層整合進 Svc.lean 後亦可 lake build Svc）。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
sh net/build.sh >/dev/null
sh sys/build.sh >/dev/null 2>&1 || true
lake build Net Sys >/dev/null
mkdir -p svc/build/Svc
LP="svc/build:.lake/build/lib/lean:$(lean --print-prefix)/lib/lean"
LEAN_PATH="$LP" lean -R svc \
  -o svc/build/Svc/Alert.olean -c svc/build/Svc/Alert.c svc/Svc/Alert.lean
LEAN_PATH="$LP" lean -c svc/build/AlertCheck.c svc/tests/AlertCheck.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o svc/build/alertcheck \
  svc/build/AlertCheck.c svc/build/Svc/Alert.c \
  .lake/build/ir/Net/Socket.c .lake/build/ir/Net/Epoll.c \
  .lake/build/ir/Sys/Process.c .lake/build/ir/Sys/Signal.c \
  net/build/leanux_net_shim.o sys/build/leanux_sys_shim.o
./svc/build/alertcheck
