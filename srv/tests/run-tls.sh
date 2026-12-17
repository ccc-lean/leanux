#!/bin/sh
# TlsCheck 執行方式（比照 srv/tests/run.sh）：@[extern] 需編譯連結。
# 用法：sh srv/tests/run-tls.sh [bench]   bench 額外跑 wrk 對照 nginx ssl。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
sh net/build.sh
sh srv/build-tls.sh
B=srv/build/tls-test
mkdir -p "$B/Net" "$B/Srv"
export LEAN_PATH="$PWD/$B${LEAN_PATH:+:$LEAN_PATH}"
for m in Socket Epoll; do
  lean --root=net -o "$B/Net/$m.olean" -c "$B/Net/$m.c" "net/Net/$m.lean"
done
mkdir -p "$B/Fs"
lean --root=fs -o "$B/Fs/Stat.olean" -c "$B/Fs/Stat.c" "fs/Fs/Stat.lean"
for m in Http H2 Server Tls; do
  lean --root=srv -o "$B/Srv/$m.olean" -c "$B/Srv/$m.c" "srv/Srv/$m.lean"
done
sh srv/build.sh >/dev/null
sh fs/build.sh >/dev/null 2>&1 || true
lean --root=srv -c "$B/TlsCheck.c" srv/tests/TlsCheck.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o "$B/tlscheck" \
  "$B/TlsCheck.c" "$B/Srv/Http.c" "$B/Srv/H2.c" "$B/Srv/Server.c" \
  "$B/Srv/Tls.c" "$B/Fs/Stat.c" \
  "$B/Net/Socket.c" "$B/Net/Epoll.c" \
  net/build/leanux_net_shim.o srv/build/leanux_tls_shim.o \
  srv/build/leanux_srv_shim.o fs/build/leanux_fs_shim.o \
  -lssl -lcrypto
echo "built: $B/tlscheck"

"$B/tlscheck" ktls

# 自簽憑證（SAN localhost/127.0.0.1）
TMP=$(mktemp -d /tmp/leanux_tls_test.XXXXXX)
trap 'kill $SRV_PID 2>/dev/null || true; kill $NGX_PID 2>/dev/null || true; rm -rf "$TMP"' EXIT
openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" \
  -subj "/CN=localhost" \
  -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" >/dev/null 2>&1

"$B/tlscheck" serve 0 "$TMP/cert.pem" "$TMP/key.pem" > "$TMP/srv.log" 2>&1 &
SRV_PID=$!
sleep 1
PORT=$(sed -n 's/^PORT=//p' "$TMP/srv.log")
echo "leanux https port=$PORT"
[ -n "$PORT" ] || { cat "$TMP/srv.log"; exit 1; }

fail=0
check() {  # check <名稱> <預期子串> <實際輸出>
  case "$3" in
    *"$2"*) echo "PASS $1" ;;
    *) echo "FAIL $1: 預期含 [$2]，實際 [$3]"; fail=1 ;;
  esac
}
check "GET /" "Hello Lean TLS" "$(curl -sk https://127.0.0.1:$PORT/)"
check "GET /hello" "hello leanux" "$(curl -sk https://127.0.0.1:$PORT/hello)"
check "POST /echo" "ping-payload" \
  "$(curl -sk -X POST --data 'ping-payload' https://127.0.0.1:$PORT/echo)"
check "404" "404" "$(curl -sk -o /dev/null -w '%{http_code}' https://127.0.0.1:$PORT/nope)"
check "keep-alive 兩請求" "hello leanux" \
  "$(curl -sk https://127.0.0.1:$PORT/hello https://127.0.0.1:$PORT/hello | tail -n 1)"
# 明文 HTTP 打 TLS port 應失敗（handshake 錯誤關閉）
if curl -s -m 3 http://127.0.0.1:$PORT/hello >/dev/null 2>&1; then
  echo "FAIL plaintext-to-tls 應失敗"; fail=1
else
  echo "PASS plaintext-to-tls 被拒"
fi

# openssl s_client：TLS 版本 + ALPN（client 廣告 h2,http/1.1，server 只選 http/1.1）
SCLIENT=$(echo | openssl s_client -connect 127.0.0.1:$PORT \
  -alpn 'h2,http/1.1' -servername localhost 2>/dev/null)
check "s_client TLS 版本" "TLSv1.3" "$SCLIENT"
check "s_client ALPN" "ALPN protocol: http/1.1" "$SCLIENT"
check "s_client cipher" "Cipher is TLS_" "$SCLIENT"

if [ "$1" = "bench" ]; then
  echo "== wrk benchmark（-t2 -c16 -d5s，loopback，自簽憑證）=="
  echo "-- leanux TLS /hello"
  wrk -t2 -c16 -d5s https://127.0.0.1:$PORT/hello 2>&1 | grep -E 'Latency|Requests/sec|Socket errors'
  mkdir -p "$TMP/www"
  printf 'hello leanux\n' > "$TMP/www/hello"
  cat > "$TMP/nginx.conf" <<EOF
events {}
http {
  access_log off;
  server {
    listen 127.0.0.1:18443 ssl;
    ssl_certificate $TMP/cert.pem;
    ssl_certificate_key $TMP/key.pem;
    root $TMP/www;
    location /hello { return 200 "hello leanux\n"; }
  }
}
EOF
  nginx -c "$TMP/nginx.conf" -p "$TMP" -g 'daemon off;' > "$TMP/nginx.log" 2>&1 &
  NGX_PID=$!
  sleep 1
  echo "-- nginx ssl /hello"
  wrk -t2 -c16 -d5s https://127.0.0.1:18443/hello 2>&1 | grep -E 'Latency|Requests/sec|Socket errors'
  kill $NGX_PID 2>/dev/null || true
  NGX_PID=
fi

kill $SRV_PID 2>/dev/null || true
SRV_PID=

# v1.8 多 worker：3 workers SO_REUSEPORT，/pid 應見多個不同 pid，
# kill 一個 worker 應自動重生，SIGTERM 父行程應優雅退出
echo "== serveTlsWorkers x3 =="
WPORT=18444
"$B/tlscheck" serve-workers $WPORT "$TMP/cert.pem" "$TMP/key.pem" 3 \
  > "$TMP/workers.log" 2>&1 &
WPID=$!
sleep 1
check "workers /hello" "hello leanux" "$(curl -sk https://127.0.0.1:$WPORT/hello)"
PIDS=""
i=0
while [ $i -lt 30 ]; do
  PIDS="$PIDS $(curl -sk https://127.0.0.1:$WPORT/pid)"
  i=$((i+1))
done
NPIDS=$(echo $PIDS | tr ' ' '\n' | sort -u | wc -l)
echo "worker pids seen: $(echo $PIDS | tr ' ' '\n' | sort -u | tr '\n' ' ')"
[ "$NPIDS" -ge 2 ] && echo "PASS workers 多 pid 分攤 ($NPIDS)" \
  || { echo "FAIL workers 只見 $NPIDS 個 pid"; fail=1; }
# 殺一個 worker -> 重生後仍可服務
VICTIM=$(echo $PIDS | tr ' ' '\n' | sort -u | head -n 1)
kill -9 "$VICTIM" 2>/dev/null || true
sleep 1
check "worker 被殺後重生服務" "hello leanux" \
  "$(curl -sk -m 3 https://127.0.0.1:$WPORT/hello)"
if [ "$1" = "bench" ]; then
  echo "-- leanux TLS workers=3 /hello wrk"
  wrk -t2 -c16 -d5s https://127.0.0.1:$WPORT/hello 2>&1 | grep -E 'Latency|Requests/sec|Socket errors'
fi
kill -TERM $WPID
wait $WPID 2>/dev/null; WEXIT=$?
check "workers SIGTERM 優雅退出" "WORKERS-DONE" "$(cat "$TMP/workers.log")"
[ "$fail" = 0 ] && echo "ALL PASS" || { echo "SOME FAILED"; exit 1; }
