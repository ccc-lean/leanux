#!/bin/sh
# PgCheck：自起 PostgreSQL（trust/md5/scram 三種 auth 各一 cluster），
# 以 postgres 使用者 initdb，跑 PgCheck 並與 psql 對照。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
PGBIN=$(ls -d /usr/lib/postgresql/*/bin | tail -n 1)
echo "postgres bin: $PGBIN"
sh net/build.sh >/dev/null
sh data/build.sh >/dev/null
lake build Data.Pg
mkdir -p data/build
lake env lean -c data/build/PgCheck.c data/tests/PgCheck.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o data/build/pgcheck \
  data/build/PgCheck.c \
  .lake/build/ir/Data/Pg.c .lake/build/ir/Net/Socket.c \
  .lake/build/ir/Tools/Hash.c .lake/build/ir/Web/Crypto.c \
  .lake/build/ir/Web/Json.c \
  net/build/leanux_net_shim.o data/build/leanux_pg_tls_shim.o -lssl -lcrypto

TMP=$(mktemp -d)
chown postgres:postgres "$TMP"
cleanup() {
  for d in "$TMP"/trust "$TMP"/md5 "$TMP"/scram "$TMP"/ssl; do
    [ -d "$d" ] && su postgres -c "$PGBIN/pg_ctl -D $d -m immediate stop" \
      >/dev/null 2>&1 || true
  done
  rm -rf "$TMP"
}
trap cleanup EXIT

start_cluster() { # name port auth
  su postgres -c "$PGBIN/initdb -D $TMP/$1 -A trust" >/dev/null
  su postgres -c "$PGBIN/pg_ctl -D $TMP/$1 -o '-p $2 -k $TMP -c listen_addresses=127.0.0.1' -l $TMP/$1.log start" >/dev/null
  if [ "$3" != "trust" ]; then
    su postgres -c "psql -h 127.0.0.1 -p $2 -U postgres -c \"SET password_encryption='$3'; ALTER USER postgres PASSWORD 'leanux-pw';\"" >/dev/null
    printf 'host all all 127.0.0.1/32 %s\nlocal all all trust\n' "$3" \
      > "$TMP/$1/pg_hba.conf"
    chown postgres:postgres "$TMP/$1/pg_hba.conf"
    su postgres -c "$PGBIN/pg_ctl -D $TMP/$1 -o '-p $2 -k $TMP -c listen_addresses=127.0.0.1' -l $TMP/$1.log restart" >/dev/null
  fi
}

echo "== trust =="
start_cluster trust 15441 trust
./data/build/pgcheck 15441 "" trust
COUNT=$(psql -h 127.0.0.1 -p 15441 -U postgres -tAc "SELECT count(*) FROM todo;")
[ "$COUNT" = "6" ] && echo "PASS psql 對照 count=6"
TITLE=$(psql -h 127.0.0.1 -p 15441 -U postgres -tAc "SELECT title FROM todo WHERE id=1;")
[ "$TITLE" = "買牛奶" ] && echo "PASS psql 對照 title=$TITLE"

echo "== md5 =="
start_cluster md5 15442 md5
./data/build/pgcheck 15442 "leanux-pw" md5
if ./data/build/pgcheck 15442 "wrong-pw" md5-bad 2>/dev/null; then
  echo "FAIL md5 錯誤密碼應被拒"; exit 1
else
  echo "PASS md5 錯誤密碼被拒"
fi

echo "== scram-sha-256 =="
start_cluster scram 15443 scram-sha-256
./data/build/pgcheck 15443 "leanux-pw" scram
if ./data/build/pgcheck 15443 "wrong-pw" scram-bad 2>/dev/null; then
  echo "FAIL scram 錯誤密碼應被拒"; exit 1
else
  echo "PASS scram 錯誤密碼被拒"
fi

echo "== ssl prefer fallback / require 被拒（trust cluster 無 SSL）=="
./data/build/pgcheck 15441 "" ssl-prefer-plain
if ./data/build/pgcheck 15441 "" ssl-require 2>/dev/null; then
  echo "FAIL ssl-require 對無 SSL server 應失敗"; exit 1
else
  echo "PASS ssl-require 對無 SSL server 被拒"
fi
echo "== ssl（自簽憑證 ssl=on）+ pool =="
start_cluster ssl 15444 trust
openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
  -keyout "$TMP/ssl/server.key" -out "$TMP/ssl/server.crt" \
  -subj "/CN=127.0.0.1" -addext "subjectAltName=IP:127.0.0.1" >/dev/null 2>&1
chmod 600 "$TMP/ssl/server.key"
chown postgres:postgres "$TMP/ssl/server.key" "$TMP/ssl/server.crt"
su postgres -c "$PGBIN/pg_ctl -D $TMP/ssl -o '-p 15444 -k $TMP -c listen_addresses=127.0.0.1 -c ssl=on' -l $TMP/ssl.log restart" >/dev/null
./data/build/pgcheck 15444 "" ssl-require
./data/build/pgcheck 15444 "" ssl-prefer
./data/build/pgcheck 15444 "" ssl-verify-ca "$TMP/ssl/server.crt"
./data/build/pgcheck 15444 "" ssl-verify-full "$TMP/ssl/server.crt"
./data/build/pgcheck 15444 "" pool
echo "ALL PASS"
