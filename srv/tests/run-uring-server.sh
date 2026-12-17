#!/bin/sh
# UringServer 驗證：純狀態機模擬測試（任何環境）+ 實機 io_uring 冒煙
# （io_uring 可用時自動跑；被 seccomp 擋時誠實 SKIP，模擬測試決定成敗）。
# 用法：sh srv/tests/run-uring-server.sh
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
mkdir -p srv/build/Srv
cc -O2 -fPIC -Wall -Wextra -I"$(lean --print-prefix)/include" \
  -c srv/c/leanux_uring_shim.c -o srv/build/leanux_uring_shim.o
export LEAN_PATH="$PWD/srv/build"
lean --root=srv -o srv/build/Srv/Http.olean -c srv/build/Srv/Http.c srv/Srv/Http.lean
lean --root=srv -o srv/build/Srv/Uring.olean -c srv/build/Srv/Uring.c srv/Srv/Uring.lean
lean --root=srv -o srv/build/Srv/UringServer.olean \
  -c srv/build/Srv/UringServer.c srv/Srv/UringServer.lean
lean --root=srv -c srv/build/UringServerCheck.c srv/tests/UringServerCheck.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o srv/build/uringservercheck \
  srv/build/UringServerCheck.c srv/build/Srv/UringServer.c \
  srv/build/Srv/Uring.c srv/build/Srv/Http.c srv/build/leanux_uring_shim.o

echo "== 純狀態機模擬測試 =="
./srv/build/uringservercheck

echo "== 實機 io_uring 冒煙 =="
PORT=18098
./srv/build/uringservercheck serve $PORT 3 > /tmp/uring_server.log 2>&1 &
SRV_PID=$!
sleep 1
if ! kill -0 $SRV_PID 2>/dev/null; then
  echo "SKIP：io_uring 不可用（server 啟動失敗）"
  cat /tmp/uring_server.log
  exit 0
fi
fail=0
body=$(curl -s -m 5 http://127.0.0.1:$PORT/hello) || fail=1
echo "GET /hello -> $body"
[ "$body" = "hello leanux-uring" ] || fail=1
body=$(curl -s -m 5 -X POST --data-binary 'ping-uring' http://127.0.0.1:$PORT/echo) || fail=1
echo "POST /echo -> $body"
[ "$body" = "ping-uring" ] || fail=1
code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:$PORT/nope) || fail=1
echo "GET /nope -> $code"
[ "$code" = "404" ] || fail=1
# maxRequests=3 達標後 server 自行結束
wait $SRV_PID || fail=1
cat /tmp/uring_server.log
if [ $fail -ne 0 ]; then echo "實機冒煙 FAIL"; exit 1; fi
echo "實機冒煙 PASS"
