#!/bin/sh
# RedisCheck：Data.Redis client 對真 redis-server 與 leanux Srv.Cache 互通測試。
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
REDIS_PORT=16380; CACHE_PORT=16381
cleanup() {
  redis-cli -p $REDIS_PORT shutdown nosave 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT
mkdir -p "$TMP/Srv" "$TMP/Data"
export LEAN_PATH="$TMP:$LEAN_PATH"
lean --root=srv -o "$TMP/Srv/Cache.olean" -c "$TMP/Srv/Cache.c" srv/Srv/Cache.lean
lean --root=data -o "$TMP/Data/Redis.olean" -c "$TMP/Data/Redis.c" data/Data/Redis.lean
lean --root=data -c "$TMP/RedisCheck.c" data/tests/RedisCheck.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o "$TMP/redischeck" \
  "$TMP/RedisCheck.c" "$TMP/Data/Redis.c" "$TMP/Srv/Cache.c" \
  net/build/Net.c net/build/Net/*.c net/build/leanux_net_shim.o srv/build/leanux_srv_shim.o

redis-server --port $REDIS_PORT --daemonize yes --dir "$TMP" \
  --save '' --appendonly no --protected-mode no
for i in $(seq 1 50); do
  redis-cli -p $REDIS_PORT ping >/dev/null 2>&1 && break
  sleep 0.1
done
"$TMP/redischeck" $REDIS_PORT $CACHE_PORT
echo "ALL OK"
