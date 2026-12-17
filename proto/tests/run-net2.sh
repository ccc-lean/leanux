#!/bin/sh
# Net2Check：手動編譯 Net2 模組（Proto.lean 總入口由平行工作者整合）
# + 連結 proto/sandbox shim（Svc.Dbus 依賴 leanux_sandbox_unix_connect）。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
sh proto/build.sh
sh svc/build-sandbox.sh
sh sys/build.sh
sh net/build.sh
lake build Svc
mkdir -p proto/build/Proto
for m in Nft WireGuard Wifi Can Bluetooth; do
  lake env env LEAN_PATH="proto/build:.lake/build/lib/lean" lean -R proto \
    -o "proto/build/Proto/$m.olean" -c "proto/build/Proto/$m.c" \
    "proto/Proto/$m.lean"
done
lake env env LEAN_PATH="proto/build:.lake/build/lib/lean" lean \
  -c proto/build/Net2Check.c proto/tests/Net2Check.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o proto/build/net2check \
  proto/build/Net2Check.c \
  proto/build/Proto/Nft.c proto/build/Proto/WireGuard.c \
  proto/build/Proto/Wifi.c proto/build/Proto/Can.c \
  proto/build/Proto/Bluetooth.c \
  .lake/build/ir/Svc/Dbus.c .lake/build/ir/Net/Socket.c \
  .lake/build/ir/Sys/Env.c \
  proto/build/leanux_proto_shim.o svc/build/leanux_sandbox_shim.o \
  sys/build/leanux_sys_shim.o net/build/leanux_net_shim.o
./proto/build/net2check
