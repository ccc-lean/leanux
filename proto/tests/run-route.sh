#!/bin/sh
# RouteCheck：編譯連結後跑單元測試，再以 python 假 BGP peer 冒煙。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
sh net/build.sh
mkdir -p proto/build/Proto net/build/Net
export LEAN_PATH="$PWD/proto/build:$PWD/net/build${LEAN_PATH:+:$LEAN_PATH}"
lean --root=net -o net/build/Net/Socket.olean -c net/build/Net/Socket.c net/Net/Socket.lean
lean --root=proto -o proto/build/Proto/Bgp.olean -c proto/build/Proto/Bgp.c proto/Proto/Bgp.lean
lean --root=proto -o proto/build/Proto/Ospf.olean -c proto/build/Proto/Ospf.c proto/Proto/Ospf.lean
lean --root=proto -c proto/build/RouteCheck.c proto/tests/RouteCheck.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o proto/build/routecheck \
  proto/build/RouteCheck.c proto/build/Proto/Bgp.c proto/build/Proto/Ospf.c \
  net/build/Net/Socket.c net/build/leanux_net_shim.o
./proto/build/routecheck

echo "== BGP 假 peer 冒煙 =="
PORT=18179
./proto/build/routecheck serve $PORT > /tmp/leanux_bgp.log 2>&1 &
SRV_PID=$!
trap 'kill $SRV_PID 2>/dev/null || true' EXIT
sleep 1
python3 - "$PORT" <<'PYEOF'
import socket, struct, sys
port = int(sys.argv[1])
def msg(ty, body=b""):
    return b"\xff"*16 + struct.pack("!HB", 19+len(body), ty) + body
def recv_msg(s):
    hdr = b""
    while len(hdr) < 19: hdr += s.recv(19-len(hdr))
    ln = struct.unpack("!H", hdr[16:18])[0]
    body = b""
    while len(body) < ln-19: body += s.recv(ln-19-len(body))
    return hdr[18], body
s = socket.create_connection(("127.0.0.1", port))
# OPEN: v4 AS65002 hold180 id 2.2.2.2
s.sendall(msg(1, struct.pack("!BHHIB", 4, 65002, 180, 0x02020202, 0)))
ty, body = recv_msg(s); assert ty == 1, ty
peer_as = struct.unpack("!H", body[1:3])[0]; assert peer_as == 65001, peer_as
print("PASS fake peer got OPEN as=65001")
ty, _ = recv_msg(s); assert ty == 4
s.sendall(msg(4))
ty, body = recv_msg(s); assert ty == 2
assert b"\x08\x0a" in body, body.hex()  # NLRI 10.0.0.0/8
print("PASS fake peer got UPDATE 10.0.0.0/8")
# 回 UPDATE 宣告 172.16.0.0/12: withdrawn=0, attrs ORIGIN+AS_PATH+NEXT_HOP
attrs = bytes([0x40,1,1,0, 0x40,2,4,2,1,0xfd,0xe9, 0x40,3,4,2,2,2,2])
upd = struct.pack("!H",0) + struct.pack("!H",len(attrs)) + attrs + bytes([12,172,16])
s.sendall(msg(2, upd))
s.close()
print("PASS fake peer session")
PYEOF
sleep 1
grep -q "SESSION open as=65002" /tmp/leanux_bgp.log && echo "PASS lean session summary" || { cat /tmp/leanux_bgp.log; exit 1; }
