#!/bin/sh
# 建 Tty C shim -> build/leanux_tty_shim.o
set -e
cd "$(dirname "$0")"
export PATH="$HOME/.elan/bin:$PATH"
mkdir -p build
cc -O2 -fPIC -Wall -I"$(lean --print-prefix)/include" -c c/leanux_tty_shim.c -o build/leanux_tty_shim.o
echo "built: build/leanux_tty_shim.o"
