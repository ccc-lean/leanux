#!/bin/sh
# ProxyCacheCheck：RESP/store 單元測試 + python socket 整合實測
# （cache SET/GET/INCR/TTL/pipelining；echo upstream 經 proxy 轉發，含雙 upstream 輪詢）。
# 手動編模組（不依賴 lakefile 的 Srv lib 接線），產物放 mktemp 目錄。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
sh net/build.sh >/dev/null
sh srv/build.sh >/dev/null
mkdir -p net/build/Net
export LEAN_PATH="$PWD/net/build${LEAN_PATH:+:$LEAN_PATH}"
for m in Socket Epoll Netlink; do
  lean --root=net -o "net/build/Net/$m.olean" -c "net/build/Net/$m.c" "net/Net/$m.lean"
done
lean --root=net -o net/build/Net.olean -c net/build/Net.c net/Net.lean

TMP=$(mktemp -d)
trap 'kill $CACHE_PID $ECHO1_PID $ECHO2_PID $PROXY_PID 2>/dev/null; rm -rf "$TMP"' EXIT
mkdir -p "$TMP/Srv"
export LEAN_PATH="$TMP:$LEAN_PATH"
for m in Cache Proxy; do
  lean --root=srv -o "$TMP/Srv/$m.olean" -c "$TMP/Srv/$m.c" "srv/Srv/$m.lean"
done
lean --root=srv -c "$TMP/ProxyCacheCheck.c" srv/tests/ProxyCacheCheck.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o "$TMP/proxycachecheck" \
  "$TMP/ProxyCacheCheck.c" "$TMP/Srv/Cache.c" "$TMP/Srv/Proxy.c" \
  net/build/Net.c net/build/Net/*.c net/build/leanux_net_shim.o srv/build/leanux_srv_shim.o

echo "== unit =="
"$TMP/proxycachecheck"

CACHE_PORT=16379; ECHO1_PORT=18080; ECHO2_PORT=18081; PROXY_PORT=18082
"$TMP/proxycachecheck" cache $CACHE_PORT & CACHE_PID=$!
"$TMP/proxycachecheck" echo $ECHO1_PORT & ECHO1_PID=$!
"$TMP/proxycachecheck" echo $ECHO2_PORT & ECHO2_PID=$!
"$TMP/proxycachecheck" proxy $PROXY_PORT $ECHO1_PORT $ECHO2_PORT & PROXY_PID=$!

echo "== integration (python socket) =="
CACHE_PORT=$CACHE_PORT PROXY_PORT=$PROXY_PORT python3 - <<'PYEOF'
import os, socket, time

cache_port = int(os.environ["CACHE_PORT"]); proxy_port = int(os.environ["PROXY_PORT"])
results = []
def check(name, ok):
    results.append(ok); print(("PASS " if ok else "FAIL ") + name)

def connect(port):
    for _ in range(50):
        try: return socket.create_connection(("127.0.0.1", port), timeout=2)
        except OSError: time.sleep(0.1)
    raise RuntimeError(f"connect {port} failed")

def cmd(sock, *args):
    out = f"*{len(args)}\r\n".encode()
    for a in args:
        b = a.encode(); out += f"${len(b)}\r\n".encode() + b + b"\r\n"
    sock.sendall(out)

def read_reply(f):
    line = f.readline().strip()
    tag, rest = line[:1], line[1:]
    if tag in b"+-:": return rest.decode()
    if tag == b"$":
        n = int(rest)
        if n < 0: return None
        data = f.read(n); f.read(2); return data.decode()
    raise RuntimeError(f"bad reply {line!r}")

s = connect(cache_port); f = s.makefile("rb")
cmd(s, "PING"); check("cache PING", read_reply(f) == "PONG")
cmd(s, "SET", "k", "v1"); check("cache SET", read_reply(f) == "OK")
cmd(s, "GET", "k"); check("cache GET", read_reply(f) == "v1")
cmd(s, "INCR", "cnt"); check("cache INCR 1", read_reply(f) == "1")
cmd(s, "INCR", "cnt"); check("cache INCR 2", read_reply(f) == "2")
cmd(s, "SET", "tmp", "x", "PX", "300"); read_reply(f)
cmd(s, "TTL", "tmp"); check("cache TTL positive", int(read_reply(f)) >= 0)
time.sleep(0.45)
cmd(s, "GET", "tmp"); check("cache expiry", read_reply(f) is None)
# pipelining：一次送兩筆
cmd(s, "SET", "p", "1"); cmd(s, "GET", "p")
check("cache pipelining", read_reply(f) == "OK" and read_reply(f) == "1")
cmd(s, "DEL", "k", "p"); check("cache DEL", read_reply(f) == "2")
s.close()

for i in range(2):  # 兩條連線，輪詢兩個 echo upstream
    s = connect(proxy_port)
    payload = f"hello-proxy-{i}".encode() * 100
    s.sendall(payload)
    got = b""
    while len(got) < len(payload):
        chunk = s.recv(65536)
        if not chunk: break
        got += chunk
    check(f"proxy echo conn{i}", got == payload)
    s.close()

print(f"{sum(results)}/{len(results)} passed")
raise SystemExit(0 if all(results) else 1)
PYEOF
echo "ALL OK"
