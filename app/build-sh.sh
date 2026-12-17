#!/bin/sh
# 建 lean-sh C shim -> app/build/leanux_sh_shim.o
set -e
cd "$(dirname "$0")"
export PATH="$HOME/.elan/bin:$PATH"
mkdir -p build
cc -O2 -fPIC -Wall -I"$(lean --print-prefix)/include" -c c/leanux_sh_shim.c -o build/leanux_sh_shim.o
echo "built: build/leanux_sh_shim.o"
