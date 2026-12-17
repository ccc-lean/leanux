#!/bin/sh
# 建 Kern C shim -> build/leanux_kern_shim.o
set -e
cd "$(dirname "$0")"
export PATH="$HOME/.elan/bin:$PATH"
mkdir -p build
cc -O2 -fPIC -Wall -I"$(lean --print-prefix)/include" -c c/leanux_kern_shim.c -o build/leanux_kern_shim.o
echo "built: build/leanux_kern_shim.o"
