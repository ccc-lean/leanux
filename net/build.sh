#!/bin/sh
# 建 Net C shim -> build/leanux_net_shim.o
set -e
cd "$(dirname "$0")"
export PATH="$HOME/.elan/bin:$PATH"
mkdir -p build
cc -O2 -fPIC -Wall -I"$(lean --print-prefix)/include" -c c/leanux_net_shim.c -o build/leanux_net_shim.o
echo "built: build/leanux_net_shim.o"
