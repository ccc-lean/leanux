#!/bin/sh
# leanux 標準化 benchmark（v1.0 效能回歸基準）
# 用法：sh packaging/bench.sh [輸出檔]
#   預設輸出 doc/benchmarks/<日期>.md，同時印到 stdout。
# 環境變數：BENCH_DURATION（wrk 秒數，預設 5）、BENCH_CONNS（預設 16）、
#           BENCH_THREADS（預設 2）、H2_REQUESTS（預設 20000）
# 需求：wrk、h2load（nghttp2-client）、openssl、curl、Lean 4.36.0
# 退化門檻見 doc/benchmarks.md：同機同條件下 RPS 低於基準 80% 視為退化警示。
set -eu
cd "$(dirname "$0")/.."
export PATH="$HOME/.elan/bin:$PATH"

DUR=${BENCH_DURATION:-5}
CONNS=${BENCH_CONNS:-16}
THREADS=${BENCH_THREADS:-2}
H2N=${H2_REQUESTS:-20000}
OUT=${1:-doc/benchmarks/$(date +%F).md}
mkdir -p "$(dirname "$OUT")" packaging/bench-build
B=packaging/bench-build
IR=.lake/build/ir
LEANC="$(lean --print-prefix)/bin/leanc"

command -v wrk >/dev/null || { echo "缺 wrk（apt install wrk）" >&2; exit 1; }
command -v h2load >/dev/null || { echo "缺 h2load（apt install nghttp2-client）" >&2; exit 1; }

echo "== lake build =="
lake build >/dev/null
for s in net fs srv web; do sh "$s/build.sh" >/dev/null; done
sh srv/build-tls.sh >/dev/null

echo "== 編譯 benchmark 執行檔 =="
lake env lean -c "$B/HttpCheck.c" srv/tests/HttpCheck.lean
"$LEANC" -O2 -o "$B/httpcheck" "$B/HttpCheck.c" \
  "$IR/Srv/Http.c" "$IR/Srv/Server.c" "$IR/Srv/Static.c" \
  "$IR/Net/Socket.c" "$IR/Net/Epoll.c" "$IR/Fs/Stat.c" \
  net/build/leanux_net_shim.o fs/build/leanux_fs_shim.o \
  srv/build/leanux_srv_shim.o
lake env lean -c "$B/TlsCheck.c" srv/tests/TlsCheck.lean
"$LEANC" -O2 -o "$B/tlscheck" "$B/TlsCheck.c" \
  "$IR/Srv/Http.c" "$IR/Srv/H2.c" "$IR/Srv/Tls.c" \
  "$IR/Net/Socket.c" "$IR/Net/Epoll.c" \
  net/build/leanux_net_shim.o srv/build/leanux_tls_shim.o -lssl -lcrypto
lake env lean -c "$B/H2Check.c" srv/tests/H2Check.lean
"$LEANC" -O2 -o "$B/h2check" "$B/H2Check.c" \
  "$IR/Srv/Http.c" "$IR/Srv/H2.c" \
  "$IR/Net/Socket.c" "$IR/Net/Epoll.c" \
  net/build/leanux_net_shim.o srv/build/leanux_srv_shim.o
lake env lean -c "$B/Hello.c" web/examples/Hello.lean
"$LEANC" -O2 -o "$B/hello" "$B/Hello.c" \
  "$IR/Web.c" "$IR/Web/Json.c" "$IR/Web/Template.c" "$IR/Web/Core.c" \
  "$IR/Web/Crypto.c" "$IR/Web/Typed.c" "$IR/Web/Multipart.c" \
  "$IR/Web/Gzip.c" "$IR/Web/Ws.c" "$IR/Web/SessionCache.c" \
  "$IR/Tools/Hash.c" \
  "$IR/Srv/Http.c" "$IR/Srv/Server.c" "$IR/Srv/Static.c" "$IR/Srv/Cache.c" \
  "$IR/Net/Socket.c" "$IR/Net/Epoll.c" "$IR/Fs/Stat.c" \
  net/build/leanux_net_shim.o fs/build/leanux_fs_shim.o \
  srv/build/leanux_srv_shim.o web/build/leanux_web_shim.o -lz

TMP=$(mktemp -d /tmp/leanux_bench.XXXXXX)
PIDS=""
cleanup() {
  for p in $PIDS; do kill "$p" 2>/dev/null || true; done
  rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

mkdir -p "$TMP/www"
printf 'static hello\n' > "$TMP/www/hello.txt"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" \
  -subj "/CN=localhost" \
  -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" >/dev/null 2>&1

wait_port() { # logfile -> 印 PORT=
  i=0
  while [ $i -lt 50 ]; do
    p=$(sed -n 's/^PORT=//p' "$1" | head -n 1)
    [ -n "$p" ] && { echo "$p"; return 0; }
    i=$((i + 1)); sleep 0.2
  done
  echo "server 未啟動，log：" >&2; cat "$1" >&2; exit 1
}

wrk_rps() { # url -> "RPS avg-latency"
  wrk -t"$THREADS" -c"$CONNS" -d"${DUR}s" "$1" 2>/dev/null | awk '
    /Requests\/sec:/ { rps = $2 }
    /Latency/ && !lat { lat = $2 }
    END { printf "%s %s", rps, lat }'
}

"$B/httpcheck" bench "$TMP/www" > "$TMP/http.log" 2>&1 &
PIDS="$PIDS $!"
HTTP_PORT=$(wait_port "$TMP/http.log")
"$B/tlscheck" serve 0 "$TMP/cert.pem" "$TMP/key.pem" > "$TMP/tls.log" 2>&1 &
PIDS="$PIDS $!"
TLS_PORT=$(wait_port "$TMP/tls.log")
H2_PORT=18091
"$B/h2check" serve "$H2_PORT" > "$TMP/h2.log" 2>&1 &
PIDS="$PIDS $!"
WEB_PORT=18092
"$B/hello" "$WEB_PORT" > "$TMP/web.log" 2>&1 &
PIDS="$PIDS $!"
sleep 1
curl -sf "http://127.0.0.1:$HTTP_PORT/hello" >/dev/null
curl -skf "https://127.0.0.1:$TLS_PORT/hello" >/dev/null
curl -sf "http://127.0.0.1:$WEB_PORT/" >/dev/null

echo "== wrk HTTP /hello =="
set -- $(wrk_rps "http://127.0.0.1:$HTTP_PORT/hello"); R1=$1; L1=$2
echo "== wrk HTTP /static/hello.txt =="
set -- $(wrk_rps "http://127.0.0.1:$HTTP_PORT/static/hello.txt"); R2=$1; L2=$2
echo "== wrk HTTPS /hello =="
set -- $(wrk_rps "https://127.0.0.1:$TLS_PORT/hello"); R3=$1; L3=$2
echo "== wrk Web / =="
set -- $(wrk_rps "http://127.0.0.1:$WEB_PORT/"); R4=$1; L4=$2
echo "== h2load h2c =="
H2OUT=$(h2load -n "$H2N" -c 10 -m 10 "http://127.0.0.1:$H2_PORT/" 2>/dev/null)
R5=$(echo "$H2OUT" | sed -n 's/.* \([0-9.]*\) req\/s.*/\1/p' | head -n 1)
L5=$(echo "$H2OUT" | awk '/time for request:/ { print $4 }')

LOAD=$(cut -d' ' -f1-3 /proc/loadavg)
{
  echo "# leanux benchmark $(date +%F)"
  echo
  echo "- 條件：loopback；wrk -t$THREADS -c$CONNS -d${DUR}s；h2load -n $H2N -c 10 -m 10"
  echo "- 機器：$(uname -srm)；nproc=$(nproc)；開始前 loadavg=$LOAD"
  echo "- 版本：leanux $(git describe --tags --always 2>/dev/null || echo unknown)（$(git rev-parse --short HEAD 2>/dev/null || echo unknown)）；$(lean --version | head -n 1)"
  echo "- 注意：VM 共用 CPU（cgroup quota 可能小於 nproc），wrk 本身佔 CPU；"
  echo "  數字僅供同機同條件回歸比較，非絕對效能宣稱。退化門檻見 doc/benchmarks.md。"
  echo
  echo "| 項目 | RPS | 平均延遲 |"
  echo "|---|---:|---:|"
  echo "| HTTP /hello（Srv.Server） | $R1 | $L1 |"
  echo "| HTTP /static/hello.txt（sendfile） | $R2 | $L2 |"
  echo "| HTTPS /hello（Srv.Tls） | $R3 | $L3 |"
  echo "| Web /（Hello 範例框架） | $R4 | $L4 |"
  echo "| HTTP/2 h2c /（h2load req/s） | $R5 | $L5 |"
} > "$OUT"
cat "$OUT"
echo "已寫入 $OUT"
