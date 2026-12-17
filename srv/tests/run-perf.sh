#!/bin/sh
# PerfCheck（v0.5）：多 worker 冒煙 + splice proxy 大流量/half-close/連線池。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
sh net/build.sh >/dev/null
sh fs/build.sh >/dev/null
sh srv/build.sh >/dev/null
mkdir -p net/build/Net fs/build/Fs srv/build/Srv
export LEAN_PATH="$PWD/srv/build:$PWD/net/build:$PWD/fs/build${LEAN_PATH:+:$LEAN_PATH}"
for m in Socket Epoll; do
  lean --root=net -o "net/build/Net/$m.olean" -c "net/build/Net/$m.c" "net/Net/$m.lean"
done
lean --root=fs -o fs/build/Fs/Stat.olean -c fs/build/Fs/Stat.c fs/Fs/Stat.lean
for m in Http Server Static Proxy; do
  lean --root=srv -o "srv/build/Srv/$m.olean" -c "srv/build/Srv/$m.c" "srv/Srv/$m.lean"
done
lean --root=srv -c srv/build/PerfCheck.c srv/tests/PerfCheck.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o srv/build/perfcheck \
  srv/build/PerfCheck.c srv/build/Srv/Http.c srv/build/Srv/Server.c \
  srv/build/Srv/Static.c srv/build/Srv/Proxy.c \
  net/build/Net/Socket.c net/build/Net/Epoll.c fs/build/Fs/Stat.c \
  net/build/leanux_net_shim.o fs/build/leanux_fs_shim.o srv/build/leanux_srv_shim.o

ROOT=/tmp/leanux_srv_test
mkdir -p "$ROOT"
printf 'static hello\n' > "$ROOT/hello.txt"
WPORT=18090; EPORT=18091; PPORT=18092
PIDS=""
cleanup() { for p in $PIDS; do kill $p 2>/dev/null || true; done; }
trap cleanup EXIT

echo "== multi-worker smoke (2 workers) =="
./srv/build/perfcheck workers $WPORT 2 "$ROOT" > /tmp/perf_workers.log 2>&1 &
WPID=$!; PIDS="$PIDS $WPID"
sleep 1
python3 - "$WPORT" <<'PYEOF'
import socket, sys
port = int(sys.argv[1]); ok = 0
for i in range(20):
    s = socket.create_connection(("127.0.0.1", port), timeout=3)
    path = "/hello" if i % 2 == 0 else "/static/hello.txt"
    s.sendall(f"GET {path} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n".encode())
    data = b""
    while True:
        chunk = s.recv(65536)
        if not chunk: break
        data += chunk
    s.close()
    assert b"200 OK" in data and (b"hello leanux" in data or b"static hello" in data), data
    ok += 1
print(f"PASS workers curl x{ok}")
PYEOF
CHILDREN=$(pgrep -P $WPID | wc -l)
echo "worker children: $CHILDREN"
[ "$CHILDREN" -eq 2 ] || { echo "FAIL expected 2 workers"; exit 1; }
echo "PASS 2 worker processes"
kill -TERM $WPID
for i in 1 2 3 4 5 6 7 8 9 10; do
  kill -0 $WPID 2>/dev/null || break
  sleep 0.5
done
if kill -0 $WPID 2>/dev/null; then echo "FAIL parent did not exit"; exit 1; fi
sleep 0.5
if pgrep -f "perfcheck workers $WPORT" >/dev/null; then
  echo "FAIL worker children remain"; pgrep -af "perfcheck workers"; exit 1
fi
grep -q STOPPED /tmp/perf_workers.log && echo "PASS SIGTERM graceful stop, children all exited"

echo "== splice proxy: large / half-close / pool reuse =="
./srv/build/perfcheck echo-id $EPORT > /tmp/perf_echo.log 2>&1 &
PIDS="$PIDS $!"
./srv/build/perfcheck proxy $PPORT $EPORT > /tmp/perf_proxy.log 2>&1 &
PIDS="$PIDS $!"
sleep 1
python3 - "$PPORT" <<'PYEOF'
import hashlib, socket, sys
port = int(sys.argv[1])
def roundtrip(payload, half_close=False):
    s = socket.create_connection(("127.0.0.1", port), timeout=10)
    s.sendall(payload)
    if half_close: s.shutdown(socket.SHUT_WR)
    got = b""
    while True:
        chunk = s.recv(65536)
        if not chunk: break
        got += chunk
        if not half_close and len(got) >= len(payload) and got.endswith(payload):
            break
    s.close()
    if got.endswith(payload):
        return got[:len(got)-len(payload)].decode().rstrip(":"), payload
    head, _, body = got.partition(b":")
    return head.decode(), body

# 連線池：兩次 client 應重用同一 upstream 連線（conn id 相同）
id1, body1 = roundtrip(b"ping-one")
assert body1 == b"ping-one", body1
import time; time.sleep(0.3)
id2, body2 = roundtrip(b"ping-two")
assert body2 == b"ping-two", body2
print(f"pool conn ids: {id1} -> {id2}")
assert id1 != "" and id2 == "", "upstream connection not reused (2nd should have no conn prefix)"
print("PASS proxy pool reuse")

# 大流量 splice：4MB 隨機資料 sha256 比對
payload = bytes((i * 31 + 7) % 256 for i in range(4 * 1024 * 1024))
_, body = roundtrip(payload)
assert hashlib.sha256(body).hexdigest() == hashlib.sha256(payload).hexdigest()
print("PASS proxy splice 4MB sha256")

# half-close：shutdown WR 後仍收到完整回應
_, body = roundtrip(b"half-close-payload" * 100, half_close=True)
assert body == b"half-close-payload" * 100
print("PASS proxy half-close")
PYEOF
echo "ALL OK"
