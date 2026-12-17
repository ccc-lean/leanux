#!/bin/sh
# 建 web shim → web/build/leanux_web_shim.o（連結需 -lz）
set -e
cd "$(dirname "$0")/.."
mkdir -p web/build
LEAN_PREFIX=$(lean --print-prefix 2>/dev/null || echo "$HOME/.elan/toolchains/leanprover--lean4---v4.36.0")
cc -O2 -fPIC -I"$LEAN_PREFIX/include" -c web/c/leanux_web_shim.c -o web/build/leanux_web_shim.o
echo "built: web/build/leanux_web_shim.o"
