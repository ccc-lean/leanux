#!/bin/sh
# MonCheck：lake build Mon（v1.9 整合後 lean_lib Mon 在 lakefile）
# + 起 python http server 供 scrape 測試。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
sh net/build.sh >/dev/null
lake build Mon >/dev/null
mkdir -p mon/build
lake env lean -c mon/build/MonCheck.c mon/tests/MonCheck.lean
IR=.lake/build/ir
"$(lean --print-prefix)/bin/leanc" -O2 -o mon/build/moncheck \
  mon/build/MonCheck.c $IR/Mon.c \
  $IR/Mon/Types.c $IR/Mon/Collect.c $IR/Mon/Store.c \
  $IR/Proc/Parse.c $IR/Proc/Stat.c \
  $IR/Proc/Meminfo.c $IR/Proc/Process.c \
  $IR/Proc/NetDev.c $IR/Proc/System.c \
  $IR/Proc/Proofs.c $IR/Proc.c \
  $IR/Net/Socket.c \
  net/build/leanux_net_shim.o

# scrape 目標：python http server 供 /metrics
TMP=$(mktemp -d)
cat > "$TMP/metrics" <<'EOF'
# TYPE test_up gauge
test_up 1
test_requests_total{path="/"} 7
EOF
(cd "$TMP" && python3 -m http.server 18199 >/dev/null 2>&1 & echo $! > "$TMP/pid")
trap 'kill $(cat "$TMP/pid") 2>/dev/null; rm -rf "$TMP"' EXIT
sleep 1
MON_SCRAPE_PORT=18199 ./mon/build/moncheck
