#!/bin/sh
# 建 SQLite shim → data/build/leanux_sqlite_shim.o（連結需 -lsqlite3）
set -e
cd "$(dirname "$0")/.."
export PATH="$HOME/.elan/bin:$PATH"
mkdir -p data/build
LEAN_PREFIX=$(lean --print-prefix 2>/dev/null || echo "$HOME/.elan/toolchains/leanprover--lean4---v4.36.0")
cc -O2 -fPIC -Wall -I"$LEAN_PREFIX/include" -c data/c/leanux_sqlite_shim.c -o data/build/leanux_sqlite_shim.o
cc -O2 -fPIC -Wall -I"$LEAN_PREFIX/include" -c data/c/leanux_pg_tls_shim.c -o data/build/leanux_pg_tls_shim.o
echo "built: data/build/leanux_sqlite_shim.o + leanux_pg_tls_shim.o（Pg 連結需 -lssl -lcrypto）"
