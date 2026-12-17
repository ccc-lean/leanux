#!/bin/sh
# ProdCheck（v1.8）：unit（含程式化 shutdown 真 socket）+ serveProd
# curl 冒煙（/metrics、429、JSON access log）+ SIGTERM drain 驗證。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
lake build Web
sh net/build.sh; sh fs/build.sh; sh srv/build.sh; sh web/build.sh
mkdir -p web/build
lake env lean -c web/build/ProdCheck.c web/tests/ProdCheck.lean
IR=.lake/build/ir
WEB_IR="$IR/Web.c $IR/Web/Json.c $IR/Web/Template.c $IR/Web/Core.c \
  $IR/Web/Crypto.c $IR/Web/Typed.c $IR/Web/Multipart.c $IR/Web/Gzip.c \
  $IR/Web/Ws.c $IR/Web/SessionCache.c $IR/Web/Prod.c $IR/Tools/Hash.c \
  $IR/Srv/Http.c $IR/Srv/Server.c $IR/Srv/Static.c $IR/Srv/Cache.c \
  $IR/Net/Socket.c $IR/Net/Epoll.c $IR/Fs/Stat.c"
SHIMS="net/build/leanux_net_shim.o fs/build/leanux_fs_shim.o \
  srv/build/leanux_srv_shim.o web/build/leanux_web_shim.o"
"$(lean --print-prefix)/bin/leanc" -O2 -o web/build/prodcheck \
  web/build/ProdCheck.c $WEB_IR $SHIMS -lz
echo "== unit =="
./web/build/prodcheck
echo "== serveProd 冒煙 =="
./web/build/prodcheck serve 18099 > web/build/prod.log 2>&1 &
PID=$!
trap 'kill $PID 2>/dev/null || true' EXIT
sleep 1
curl -s -H 'X-Forwarded-For: 1.1.1.1' http://127.0.0.1:18099/ | grep -q 'prod-ok'; echo "PASS curl /"
curl -s http://127.0.0.1:18099/metrics > web/build/metrics.txt
grep -q 'http_requests_total{method="GET",status="200"} 1' web/build/metrics.txt; echo "PASS curl /metrics counter"
grep -q '# TYPE http_request_duration_seconds histogram' web/build/metrics.txt; echo "PASS curl /metrics histogram"
# burst=3 已用 1 次（1.1.1.1），再打 3 次：第 4 次應 429
CODES=""
for i in 1 2 3; do
  CODES="$CODES $(curl -s -o /dev/null -w '%{http_code}' \
    -H 'X-Forwarded-For: 1.1.1.1' http://127.0.0.1:18099/)"
done
echo "rate codes:$CODES"
echo "$CODES" | grep -q '429'; echo "PASS curl rate limit 429"
CODE=$(curl -s -o /dev/null -w '%{http_code}' \
  -H 'X-Forwarded-For: 2.2.2.2' http://127.0.0.1:18099/)
[ "$CODE" = "200" ] && echo "PASS curl rate limit per-ip"
curl -s -D - -o /dev/null -H 'X-Forwarded-For: 1.1.1.1' \
  http://127.0.0.1:18099/ | grep -qi 'Retry-After:'; echo "PASS curl Retry-After header"
grep -q '"method":"GET","path":"/","status":200' web/build/prod.log; echo "PASS access log json"
grep -q '"client_ip":"1.1.1.1"' web/build/prod.log; echo "PASS access log client_ip"
echo "== SIGTERM drain =="
curl -s -H 'X-Forwarded-For: 3.3.3.3' http://127.0.0.1:18099/slow > web/build/slow.txt &
CURLPID=$!
sleep 0.2
kill -TERM $PID
wait $CURLPID
grep -q 'slow-ok' web/build/slow.txt; echo "PASS slow request drained"
wait $PID
echo "PASS serveProd exited 0 on SIGTERM"
trap - EXIT
grep -q 'drain 完成' web/build/prod.log; echo "PASS drain log"
grep -q 'serveProd returned served=' web/build/prod.log; echo "PASS serveProd returned"
echo "ALL PASS"
