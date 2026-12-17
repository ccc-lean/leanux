#!/bin/sh
# DesktopCheck 執行方式：編譯連結（extern）+ 自起 session bus +
# python 假服務（Notifications/Secrets/Avahi/NetworkManager）冒煙。
# 真實服務多在 system bus / 桌面 session，VM 無法驗證（見 README-desktop）。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
sh svc/build-sandbox.sh >/dev/null
sh net/build.sh >/dev/null
sh sys/build.sh >/dev/null 2>&1 || true
lake build Net Sys Svc >/dev/null
mkdir -p svc/build/Svc
LP="svc/build:.lake/build/lib/lean:$(lean --print-prefix)/lib/lean"
# Desktop 尚未進 Svc 總入口（父層整合），手動編 olean + C
LEAN_PATH="$LP" lean -R svc \
  -o svc/build/Svc/Dbus.olean -c svc/build/Svc/Dbus.c svc/Svc/Dbus.lean
LEAN_PATH="$LP" lean -R svc \
  -o svc/build/Svc/Desktop.olean -c svc/build/Svc/Desktop.c svc/Svc/Desktop.lean
LEAN_PATH="$LP" lean -c svc/build/DesktopCheck.c svc/tests/DesktopCheck.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o svc/build/desktopcheck \
  svc/build/DesktopCheck.c svc/build/Svc/Desktop.c \
  svc/build/Svc/Dbus.c \
  .lake/build/ir/Net/Socket.c .lake/build/ir/Sys/Env.c \
  svc/build/leanux_sandbox_shim.o net/build/leanux_net_shim.o \
  sys/build/leanux_sys_shim.o

# 假服務（python-dbus + GLib mainloop）
cat > svc/build/fake_desktop.py <<'PYEOF'
import dbus, dbus.service
from dbus.mainloop.glib import DBusGMainLoop
from gi.repository import GLib

DBusGMainLoop(set_as_default=True)
bus = dbus.SessionBus()

class Notifications(dbus.service.Object):
    @dbus.service.method("org.freedesktop.Notifications",
                         in_signature="susssasa{sv}i", out_signature="u")
    def Notify(self, app, replaces, icon, summary, body, actions, hints, timeout):
        assert summary == "Hello from Lean", summary
        assert int(hints["urgency"]) == 1
        return dbus.UInt32(42)
    @dbus.service.method("org.freedesktop.Notifications",
                         in_signature="u", out_signature="")
    def CloseNotification(self, nid):
        assert int(nid) == 42
    @dbus.service.method("org.freedesktop.Notifications",
                         in_signature="", out_signature="as")
    def GetCapabilities(self):
        return ["body", "actions", "icon-static"]
    @dbus.service.method("org.freedesktop.Notifications",
                         in_signature="", out_signature="ssss")
    def GetServerInformation(self):
        return ("leanux-fake", "leanux", "1.6", "1.2")

class Secrets(dbus.service.Object):
    @dbus.service.method("org.freedesktop.secrets.Service",
                         in_signature="sv", out_signature="vo")
    def OpenSession(self, algorithm, input):
        assert algorithm == "plain"
        return (dbus.String(""), dbus.ObjectPath("/org/freedesktop/secrets/session/s1"))
    @dbus.service.method("org.freedesktop.secrets.Service",
                         in_signature="a{ss}", out_signature="aoao")
    def SearchItems(self, attrs):
        assert attrs.get("application") == "leanux"
        return ([dbus.ObjectPath("/org/freedesktop/secrets/collection/login/1")],
                [dbus.ObjectPath("/org/freedesktop/secrets/collection/login/2")])
    @dbus.service.method("org.freedesktop.secrets.Service",
                         in_signature="s", out_signature="o")
    def ReadAlias(self, name):
        return dbus.ObjectPath("/org/freedesktop/secrets/collection/login")

class Avahi(dbus.service.Object):
    @dbus.service.method("org.freedesktop.Avahi.Server",
                         in_signature="", out_signature="s")
    def GetVersionString(self):
        return "avahi 0.8-fake"
    @dbus.service.method("org.freedesktop.Avahi.Server",
                         in_signature="", out_signature="s")
    def GetHostName(self):
        return "leanuxhost"
    @dbus.service.method("org.freedesktop.Avahi.Server",
                         in_signature="", out_signature="s")
    def GetDomainName(self):
        return "local"

class NetworkManager(dbus.service.Object):
    @dbus.service.method("org.freedesktop.NetworkManager",
                         in_signature="", out_signature="ao")
    def GetDevices(self):
        return [dbus.ObjectPath("/org/freedesktop/NetworkManager/Devices/1"),
                dbus.ObjectPath("/org/freedesktop/NetworkManager/Devices/2")]
    @dbus.service.method("org.freedesktop.DBus.Properties",
                         in_signature="ss", out_signature="v")
    def Get(self, iface, prop):
        if prop == "State":
            return dbus.UInt32(70)
        if prop == "Version":
            return dbus.String("1.46.0-fake")
        raise dbus.exceptions.DBusException("unknown prop")

names = [dbus.service.BusName(n, bus) for n in (
    "org.freedesktop.Notifications", "org.freedesktop.secrets",
    "org.freedesktop.Avahi", "org.freedesktop.NetworkManager")]
objs = [
    Notifications(bus, "/org/freedesktop/Notifications"),
    Secrets(bus, "/org/freedesktop/secrets"),
    Avahi(bus, "/"),
    NetworkManager(bus, "/org/freedesktop/NetworkManager"),
]
print("fake desktop services ready", flush=True)
GLib.MainLoop().run()
PYEOF

ADDR=$(dbus-daemon --session --fork --print-address=1 --print-pid=2 2>/tmp/leanux-desktop.pid)
PID=$(cat /tmp/leanux-desktop.pid)
echo "dbus-daemon addr=$ADDR pid=$PID"
DBUS_SESSION_BUS_ADDRESS="$ADDR" python3 svc/build/fake_desktop.py &
FAKE_PID=$!
sleep 1
# 對照：notify-send 打假服務（libnotify-bin）
echo "--- notify-send 對照 ---"
DBUS_SESSION_BUS_ADDRESS="$ADDR" notify-send "Hello from Lean" "via notify-send" \
  && echo "notify-send ok" || echo "notify-send failed (fake assert summary only)"
echo "--- DesktopCheck ---"
set +e
DBUS_TEST_ADDR="$ADDR" ./svc/build/desktopcheck
RC=$?
set -e
kill "$FAKE_PID" "$PID" 2>/dev/null || true
exit $RC
