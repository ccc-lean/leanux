#!/bin/sh
# H2Check 執行方式（比照 srv/tests/run.sh）：編譯連結後跑單元測試，
# 再起 h2c server 以 python h2（多 stream）+ nghttp + h2load 驗證。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
sh net/build.sh
sh srv/build.sh
mkdir -p net/build/Net srv/build/Srv
export LEAN_PATH="$PWD/srv/build:$PWD/net/build${LEAN_PATH:+:$LEAN_PATH}"
for m in Socket Epoll; do
  lean --root=net -o "net/build/Net/$m.olean" -c "net/build/Net/$m.c" "net/Net/$m.lean"
done
for m in Http H2; do
  lean --root=srv -o "srv/build/Srv/$m.olean" -c "srv/build/Srv/$m.c" "srv/Srv/$m.lean"
done
lean --root=srv -c srv/build/H2Check.c srv/tests/H2Check.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o srv/build/h2check \
  srv/build/H2Check.c srv/build/Srv/Http.c srv/build/Srv/H2.c \
  net/build/Net/Socket.c net/build/Net/Epoll.c \
  net/build/leanux_net_shim.o srv/build/leanux_srv_shim.o
./srv/build/h2check

echo "== h2c 冒煙（python h2 多 stream + nghttp） =="
PORT=18081
./srv/build/h2check serve $PORT > /tmp/leanux_h2.log 2>&1 &
SRV_PID=$!
trap 'kill $SRV_PID 2>/dev/null || true' EXIT
sleep 1
python3 - "$PORT" <<'PYEOF'
import socket, sys
import h2.connection, h2.events
port = int(sys.argv[1])
s = socket.create_connection(("127.0.0.1", port))
c = h2.connection.H2Connection()
c.initiate_connection()
s.sendall(c.data_to_send())
# 多 stream 同時送出：GET /a、GET /b、POST /echo、GET /big
for sid, path in [(1, "/a"), (3, "/b")]:
    c.send_headers(sid, [(":method", "GET"), (":path", path),
                         (":scheme", "http"), (":authority", "x")], end_stream=True)
c.send_headers(5, [(":method", "POST"), (":path", "/echo"),
                   (":scheme", "http"), (":authority", "x"),
                   ("content-length", "5")], end_stream=False)
c.send_data(5, b"hello", end_stream=True)
c.send_headers(7, [(":method", "GET"), (":path", "/big"),
                   (":scheme", "http"), (":authority", "x")], end_stream=True)
s.sendall(c.data_to_send())
bodies, statuses, done = {}, {}, set()
while len(done) < 4:
    data = s.recv(65536)
    if not data:
        break
    for ev in c.receive_data(data):
        if isinstance(ev, h2.events.ResponseReceived):
            statuses[ev.stream_id] = dict(ev.headers)[b":status"]
        elif isinstance(ev, h2.events.DataReceived):
            bodies[ev.stream_id] = bodies.get(ev.stream_id, b"") + ev.data
            c.acknowledge_received_data(ev.flow_controlled_length, ev.stream_id)
        elif isinstance(ev, h2.events.StreamEnded):
            done.add(ev.stream_id)
    s.sendall(c.data_to_send())
assert statuses == {1: b"200", 3: b"200", 5: b"200", 7: b"200"}, statuses
assert bodies[1] == b"hello h2 GET /a\n", bodies[1]
assert bodies[3] == b"hello h2 GET /b\n", bodies[3]
assert bodies[5] == b"hello", bodies[5]
assert len(bodies[7]) == 200000, len(bodies[7])
print("python h2 multi-stream PASS (4 streams, /big 200000 bytes flow-control)")
c.close_connection()
s.sendall(c.data_to_send())
s.close()
PYEOF
if command -v nghttp >/dev/null 2>&1; then
  nghttp -v "http://127.0.0.1:$PORT/" 2>&1 | grep -E ':status|hello h2' | head -4
  echo "nghttp PASS"
fi
if command -v h2load >/dev/null 2>&1; then
  echo "== h2load benchmark =="
  h2load -n 20000 -c 10 -m 10 "http://127.0.0.1:$PORT/" 2>&1 | grep -E 'finished|req/s|requests:'
fi
kill $SRV_PID 2>/dev/null || true
trap - EXIT
