#!/bin/sh
# HTTP/2 over TLS 整合測試（v0.9）：ALPN 協商 h2 / http/1.1 同 port 雙協定。
# 用法：sh srv/tests/run-h2tls.sh [bench]   bench 額外跑 h2load https benchmark。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
sh net/build.sh
sh srv/build.sh
sh srv/build-tls.sh
B=srv/build/h2tls-test
mkdir -p "$B/Net" "$B/Srv"
export LEAN_PATH="$PWD/$B${LEAN_PATH:+:$LEAN_PATH}"
for m in Socket Epoll; do
  lean --root=net -o "$B/Net/$m.olean" -c "$B/Net/$m.c" "net/Net/$m.lean"
done
for m in Http H2 Tls; do
  lean --root=srv -o "$B/Srv/$m.olean" -c "$B/Srv/$m.c" "srv/Srv/$m.lean"
done
# 測試主程式（產生於 build 目錄，不新增 tests 檔）
cat > "$B/H2TlsMain.lean" <<'EOF'
import Srv.Tls

def handler (req : Srv.Request) : IO Srv.Response := do
  if req.target == "/echo" then
    return { status := 200, headers := [("content-type", "text/plain")],
             body := .bytes req.body }
  else if req.target == "/big" then
    return Srv.Response.text 200 (String.ofList (List.replicate 200000 'x'))
  else if req.target == "/hello" then
    return Srv.Response.text 200 "hello leanux\n"
  else
    return Srv.Response.text 200 s!"hello h2 {req.method} {req.target} {req.version}\n"

def main (args : List String) : IO UInt32 := do
  match args with
  | portStr :: cert :: key :: _ =>
    let cfg : Srv.TlsConfig :=
      { certFile := cert, keyFile := key, port := portStr.toNat! }
    let srv ← Srv.bindH2Tls cfg handler
    IO.println s!"PORT={← srv.port}"
    (← IO.getStdout).flush
    let served ← srv.run
    IO.println s!"SERVED={served}"
    return 0
  | _ =>
    IO.eprintln "usage: h2tlsmain <port> <cert> <key>"
    return 2
EOF
lean --root=srv -c "$B/H2TlsMain.c" "$B/H2TlsMain.lean"
"$(lean --print-prefix)/bin/leanc" -O2 -o "$B/h2tlsmain" \
  "$B/H2TlsMain.c" "$B/Srv/Http.c" "$B/Srv/H2.c" "$B/Srv/Tls.c" \
  "$B/Net/Socket.c" "$B/Net/Epoll.c" \
  net/build/leanux_net_shim.o srv/build/leanux_srv_shim.o \
  srv/build/leanux_tls_shim.o -lssl -lcrypto
echo "built: $B/h2tlsmain"

TMP=$(mktemp -d /tmp/leanux_h2tls_test.XXXXXX)
trap 'kill $SRV_PID 2>/dev/null || true; rm -rf "$TMP"' EXIT
openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" \
  -subj "/CN=localhost" \
  -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" >/dev/null 2>&1

"$B/h2tlsmain" 0 "$TMP/cert.pem" "$TMP/key.pem" > "$TMP/srv.log" 2>&1 &
SRV_PID=$!
sleep 1
PORT=$(sed -n 's/^PORT=//p' "$TMP/srv.log")
echo "leanux h2+tls port=$PORT"
[ -n "$PORT" ] || { cat "$TMP/srv.log"; exit 1; }

fail=0
check() {
  case "$3" in
    *"$2"*) echo "PASS $1" ;;
    *) echo "FAIL $1: 預期含 [$2]，實際 [$3]"; fail=1 ;;
  esac
}

# ALPN 協商：只廣告 h2 / 只廣告 http/1.1 / 兩者（server 偏好 h2）
for spec in "h2|ALPN protocol: h2" "http/1.1|ALPN protocol: http/1.1" \
            "h2,http/1.1|ALPN protocol: h2"; do
  alpn=${spec%%|*}; expect=${spec#*|}
  OUT=$(echo | openssl s_client -connect 127.0.0.1:$PORT \
    -alpn "$alpn" -servername localhost 2>/dev/null)
  check "s_client ALPN [$alpn]" "$expect" "$OUT"
done

# curl 同 port 雙協定
check "curl --http2 body" "hello leanux" \
  "$(curl -sk --http2 https://127.0.0.1:$PORT/hello)"
check "curl --http2 version" "2" \
  "$(curl -sk --http2 -o /dev/null -w '%{http_version}' https://127.0.0.1:$PORT/hello)"
check "curl --http2 handler 見 HTTP/2" "hello h2 GET /a HTTP/2" \
  "$(curl -sk --http2 https://127.0.0.1:$PORT/a)"
check "curl --http1.1 body" "hello leanux" \
  "$(curl -sk --http1.1 https://127.0.0.1:$PORT/hello)"
check "curl --http1.1 version" "1.1" \
  "$(curl -sk --http1.1 -o /dev/null -w '%{http_version}' https://127.0.0.1:$PORT/hello)"
check "curl --http2 POST /echo" "ping-payload" \
  "$(curl -sk --http2 -X POST --data 'ping-payload' https://127.0.0.1:$PORT/echo)"

# nghttp（-y 不驗證自簽憑證）
if command -v nghttp >/dev/null 2>&1; then
  OUT=$(nghttp -y -v "https://127.0.0.1:$PORT/" 2>&1)
  check "nghttp https :status" ":status: 200" "$OUT"
  check "nghttp https body" "hello h2 GET / HTTP/2" "$OUT"
fi

# python h2 + ssl 多 stream（ALPN 斷言 + 4 stream + /big flow control）
python3 - "$PORT" <<'PYEOF'
import socket, ssl, sys
import h2.connection, h2.events
port = int(sys.argv[1])
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
ctx.check_hostname = False
ctx.verify_mode = ssl.CERT_NONE
ctx.set_alpn_protocols(["h2"])
raw = socket.create_connection(("127.0.0.1", port))
s = ctx.wrap_socket(raw, server_hostname="localhost")
assert s.selected_alpn_protocol() == "h2", s.selected_alpn_protocol()
print("python ssl ALPN h2 PASS, TLS:", s.version())
c = h2.connection.H2Connection()
c.initiate_connection()
s.sendall(c.data_to_send())
for sid, path in [(1, "/a"), (3, "/b")]:
    c.send_headers(sid, [(":method", "GET"), (":path", path),
                         (":scheme", "https"), (":authority", "x")], end_stream=True)
c.send_headers(5, [(":method", "POST"), (":path", "/echo"),
                   (":scheme", "https"), (":authority", "x"),
                   ("content-length", "5")], end_stream=False)
c.send_data(5, b"hello", end_stream=True)
c.send_headers(7, [(":method", "GET"), (":path", "/big"),
                   (":scheme", "https"), (":authority", "x")], end_stream=True)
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
assert bodies[1] == b"hello h2 GET /a HTTP/2\n", bodies[1]
assert bodies[5] == b"hello", bodies[5]
assert len(bodies[7]) == 200000, len(bodies[7])
print("python h2+tls multi-stream PASS (4 streams, /big 200000 bytes)")
c.close_connection()
s.sendall(c.data_to_send())
s.close()
PYEOF
echo "PASS python h2+tls"

if [ "$1" = "bench" ] && command -v h2load >/dev/null 2>&1; then
  echo "== h2load https benchmark（-n 20000 -c 10 -m 10，loopback）=="
  h2load -n 20000 -c 10 -m 10 "https://127.0.0.1:$PORT/hello" 2>&1 \
    | grep -E 'finished|req/s|requests:|status codes'
fi

kill $SRV_PID 2>/dev/null || true
SRV_PID=
[ "$fail" = 0 ] && echo "ALL PASS" || { echo "SOME FAILED"; exit 1; }
