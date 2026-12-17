#!/bin/sh
# WebCheck：純函數測試（--run）+ 真實 server 冒煙（編譯 exe 連結 shim）。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
lake build Web
lake env lean --run web/tests/WebCheck.lean
sh net/build.sh; sh fs/build.sh; sh srv/build.sh; sh web/build.sh
mkdir -p web/build
for f in tests/WebCheck examples/Hello examples/Guestbook examples/Chat \
         examples/JwtApi examples/Upload; do
  name=$(basename "$f")
  lake env lean -c "web/build/$name.c" "web/$f.lean"
done
IR=.lake/build/ir
WEB_IR="$IR/Web.c $IR/Web/Json.c $IR/Web/Template.c $IR/Web/Core.c \
  $IR/Web/Crypto.c $IR/Web/Typed.c $IR/Web/Multipart.c $IR/Web/Gzip.c \
  $IR/Web/Ws.c $IR/Web/SessionCache.c $IR/Web/Prod.c $IR/Tools/Hash.c \
  $IR/Srv/Http.c $IR/Srv/Server.c $IR/Srv/Static.c $IR/Srv/Cache.c \
  $IR/Net/Socket.c $IR/Net/Epoll.c $IR/Fs/Stat.c"
SHIMS="net/build/leanux_net_shim.o fs/build/leanux_fs_shim.o \
  srv/build/leanux_srv_shim.o web/build/leanux_web_shim.o"
for name in WebCheck Hello Guestbook Chat JwtApi Upload; do
  lower=$(echo "$name" | tr 'A-Z' 'a-z')
  "$(lean --print-prefix)/bin/leanc" -O2 -o "web/build/$lower" \
    "web/build/$name.c" $WEB_IR $SHIMS -lz
done
echo "== server 冒煙 =="
./web/build/webcheck serve 18080 > web/build/server.log 2>&1 &
PID=$!
trap 'kill $PID 2>/dev/null || true' EXIT
sleep 1
curl -s http://127.0.0.1:18080/ | grep -q 'Hello Lean' && echo "PASS curl /"
curl -s http://127.0.0.1:18080/user/42 | grep -q 'user 42' && echo "PASS curl /user/42"
CODE=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:18080/user/abc)
[ "$CODE" = "422" ] && echo "PASS curl typed 422"
curl -s -X POST -d 'ping' http://127.0.0.1:18080/echo | grep -q 'ping' && echo "PASS curl POST /echo"
CODE=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:18080/nope)
[ "$CODE" = "404" ] && echo "PASS curl 404"
curl -s http://127.0.0.1:18080/openapi.json | grep -q '/user/{id}' && echo "PASS curl openapi.json"
curl -s http://127.0.0.1:18080/docs | grep -q 'WebCheck API' && echo "PASS curl /docs"
echo -n 'upload-content-123' > web/build/up.txt
curl -s -F file=@web/build/up.txt http://127.0.0.1:18080/upload | grep -q 'upload-content-123' && echo "PASS curl upload"
curl -s -H 'Accept-Encoding: gzip' -D web/build/gz.head http://127.0.0.1:18080/big > web/build/big.gz
grep -qi 'Content-Encoding: gzip' web/build/gz.head && echo "PASS curl gzip header"
gzip -dc web/build/big.gz | grep -q 'leanux-web-gzip-' && echo "PASS curl gzip body"
TOKEN=$(curl -s -X POST -H 'Content-Type: application/json' -d '{"user":"amy"}' \
  http://127.0.0.1:18080/login | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')
curl -s -H "Authorization: Bearer $TOKEN" http://127.0.0.1:18080/me | grep -q 'amy' && echo "PASS curl jwt /me"
CODE=$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer bad.token.here" http://127.0.0.1:18080/me)
[ "$CODE" = "401" ] && echo "PASS curl jwt 401"
rm -f web/build/cookies.txt
C1=$(curl -s -c web/build/cookies.txt http://127.0.0.1:18080/count)
C2=$(curl -s -b web/build/cookies.txt http://127.0.0.1:18080/count)
[ "$C1" = "1" ] && [ "$C2" = "2" ] && echo "PASS curl session-cache count $C1->$C2"
curl -s http://127.0.0.1:18080/events | grep -q 'data: hello' && echo "PASS curl sse"
python3 web/tests/ws_smoke.py 18080
kill $PID; trap - EXIT
./web/build/guestbook 18081 > web/build/guestbook.log 2>&1 &
PID=$!
trap 'kill $PID 2>/dev/null || true' EXIT
sleep 1
curl -s http://127.0.0.1:18081/ | grep -q '留言板' && echo "PASS guestbook /"
curl -s -X POST -d 'name=amy&text=hello' http://127.0.0.1:18081/add > /dev/null
curl -s http://127.0.0.1:18081/api/messages | grep -q 'amy' && echo "PASS guestbook api"
kill $PID; trap - EXIT
echo "ALL PASS"
