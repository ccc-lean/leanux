#!/bin/sh
# DbusCheck 執行方式：編譯連結（extern）+ 自起 dbus-daemon session bus 冒煙。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
sh svc/build-sandbox.sh
sh net/build.sh >/dev/null
sh sys/build.sh >/dev/null 2>&1 || true
lake build Net Sys >/dev/null
mkdir -p svc/build/Svc
# Svc.Dbus / Svc.Sandbox 尚未進 lakefile（父層整合），手動編 olean + C
LP="svc/build:.lake/build/lib/lean:$(lean --print-prefix)/lib/lean"
LEAN_PATH="$LP" lean -R svc \
  -o svc/build/Svc/Sandbox.olean -c svc/build/Svc/Sandbox.c svc/Svc/Sandbox.lean
LEAN_PATH="$LP" lean -R svc \
  -o svc/build/Svc/Dbus.olean -c svc/build/Svc/Dbus.c svc/Svc/Dbus.lean
LEAN_PATH="$LP" lean -c svc/build/DbusCheck.c svc/tests/DbusCheck.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o svc/build/dbuscheck \
  svc/build/DbusCheck.c svc/build/Svc/Dbus.c svc/build/Svc/Sandbox.c \
  .lake/build/ir/Net/Socket.c .lake/build/ir/Sys/Env.c \
  svc/build/leanux_sandbox_shim.o net/build/leanux_net_shim.o \
  sys/build/leanux_sys_shim.o

# 起 session bus（--fork 印位址），跑完 kill
ADDR=$(dbus-daemon --session --fork --print-address=1 --print-pid=2 2>/tmp/leanux-dbus.pid)
PID=$(cat /tmp/leanux-dbus.pid)
echo "dbus-daemon addr=$ADDR pid=$PID"
# 對照：dbus-send ListNames
echo "--- dbus-send ListNames (對照) ---"
DBUS_SESSION_BUS_ADDRESS="$ADDR" dbus-send --session --print-reply --dest=org.freedesktop.DBus \
  /org/freedesktop/DBus org.freedesktop.DBus.ListNames 2>&1 | head -n 8 || true
echo "--- DbusCheck ---"
set +e
DBUS_TEST_ADDR="$ADDR" ./svc/build/dbuscheck
RC=$?
set -e
kill "$PID" 2>/dev/null || true
exit $RC
