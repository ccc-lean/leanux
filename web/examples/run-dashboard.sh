#!/bin/sh
# Dashboard 範例：建置 + curl 冒煙（v1.9 part C）。
# 用法：sh web/examples/run-dashboard.sh [port]   # 預設 18082，冒煙後結束
# 只建置不冒煙：BUILD_ONLY=1 sh web/examples/run-dashboard.sh
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
PORT=${1:-18082}
lake build Web Proc
sh net/build.sh; sh fs/build.sh; sh srv/build.sh; sh web/build.sh
mkdir -p web/build
lake env lean -c web/build/Dashboard.c web/examples/Dashboard.lean
IR=.lake/build/ir
"$(lean --print-prefix)/bin/leanc" -O2 -o web/build/dashboard \
  web/build/Dashboard.c \
  $IR/Web.c $IR/Web/Json.c $IR/Web/Template.c $IR/Web/Core.c \
  $IR/Web/Crypto.c $IR/Web/Typed.c $IR/Web/Multipart.c $IR/Web/Gzip.c \
  $IR/Web/Ws.c $IR/Web/SessionCache.c $IR/Web/Prod.c $IR/Tools/Hash.c \
  $IR/Srv/Http.c $IR/Srv/Server.c $IR/Srv/Static.c $IR/Srv/Cache.c \
  $IR/Net/Socket.c $IR/Net/Epoll.c $IR/Fs/Stat.c \
  $IR/Proc.c $IR/Proc/Parse.c $IR/Proc/Stat.c $IR/Proc/Meminfo.c \
  $IR/Proc/Process.c $IR/Proc/NetDev.c $IR/Proc/System.c $IR/Proc/Proofs.c \
  net/build/leanux_net_shim.o fs/build/leanux_fs_shim.o \
  srv/build/leanux_srv_shim.o web/build/leanux_web_shim.o -lz
echo "built: web/build/dashboard"
[ -n "$BUILD_ONLY" ] && exit 0
./web/build/dashboard "$PORT" > web/build/dashboard.log 2>&1 &
PID=$!
trap 'kill $PID 2>/dev/null || true' EXIT
sleep 3
curl -s "http://127.0.0.1:$PORT/healthz" | grep -q '^ok$' && echo "PASS curl /healthz"
curl -s "http://127.0.0.1:$PORT/" > web/build/dashboard.html
grep -q 'leanux dashboard' web/build/dashboard.html && echo "PASS curl / title"
grep -q '<svg' web/build/dashboard.html && echo "PASS curl / svg sparkline"
grep -q 'http-equiv="refresh"' web/build/dashboard.html && echo "PASS curl / auto-refresh"
grep -q 'Top processes' web/build/dashboard.html && echo "PASS curl / top processes"
curl -s "http://127.0.0.1:$PORT/api/metrics" > web/build/dashboard.json
python3 - <<'EOF'
import json
m = json.load(open('web/build/dashboard.json'))
assert 0 <= m['cpuPercent'] <= 100, m['cpuPercent']
assert m['mem']['totalBytes'] > 0 and 0 <= m['mem']['percent'] <= 100
assert m['cores'] >= 1 and len(m['perCpuPercent']) >= 1
assert m['sampleCount'] >= 2, m['sampleCount']
assert len(m['history']['cpu']) == m['sampleCount']
assert len(m['topProcesses']) >= 1 and m['topProcesses'][0]['pid'] > 0
assert len(m['net']) >= 1
print(f"PASS curl /api/metrics cpu={m['cpuPercent']}% mem={m['mem']['percent']}% "
      f"load1={m['load']['one']} cores={m['cores']} samples={m['sampleCount']} "
      f"top={m['topProcesses'][0]['comm']}")
EOF
kill $PID; trap - EXIT
echo "ALL PASS"
