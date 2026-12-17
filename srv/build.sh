#!/bin/sh
# 建 Srv C shims -> build/leanux_srv_shim.o, build/leanux_uring_shim.o
set -e
cd "$(dirname "$0")"
export PATH="$HOME/.elan/bin:$PATH"
mkdir -p build
cc -O2 -fPIC -Wall -I"$(lean --print-prefix)/include" -c c/leanux_srv_shim.c -o build/leanux_srv_shim.o
cc -O2 -fPIC -Wall -I"$(lean --print-prefix)/include" -c c/leanux_uring_shim.c -o build/leanux_uring_shim.o
echo "built: build/leanux_srv_shim.o build/leanux_uring_shim.o"
