#!/bin/sh
# io_uring server benchmark（實機用；VM seccomp 擋 io_uring 時 SKIP）。
# 對照 epoll 版：先跑 sh srv/tests/run.sh 建 httpcheck，再比同條件 wrk。
# 用法：sh srv/tests/bench-uring.sh [seconds] [connections]
set -e
cd "$(dirname "$0")/../.."
DUR=${1:-5}
CONN=${2:-16}
PORT=18098
if [ ! -x srv/build/uringservercheck ]; then
  sh srv/tests/run-uring-server.sh > /dev/null
fi
command -v wrk > /dev/null || { echo "需安裝 wrk（apt install wrk）"; exit 1; }

./srv/build/uringservercheck serve $PORT 0 > /tmp/uring_bench.log 2>&1 &
SRV_PID=$!
trap 'kill $SRV_PID 2>/dev/null || true' EXIT
sleep 1
if ! kill -0 $SRV_PID 2>/dev/null; then
  echo "SKIP：io_uring 不可用（多半 seccomp 擋 io_uring_setup）"
  cat /tmp/uring_bench.log
  exit 0
fi
echo "== leanux io_uring /hello wrk -t2 -c$CONN -d${DUR}s =="
wrk -t2 -c"$CONN" -d"${DUR}s" http://127.0.0.1:$PORT/hello
kill $SRV_PID 2>/dev/null || true
trap - EXIT
echo "（對照：epoll 版數字見 srv/README-perf.md；nginx 同條件另跑）"
