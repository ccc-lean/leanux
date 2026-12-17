#!/bin/sh
# 建 TLS C shim -> build/leanux_tls_shim.o（連結時加 -lssl -lcrypto）
set -e
cd "$(dirname "$0")"
export PATH="$HOME/.elan/bin:$PATH"
mkdir -p build
cc -O2 -fPIC -Wall -I"$(lean --print-prefix)/include" \
  -c c/leanux_tls_shim.c -o build/leanux_tls_shim.o
echo "built: build/leanux_tls_shim.o"
