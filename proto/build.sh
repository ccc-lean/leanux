#!/bin/sh
# 建 proto shim → proto/build/leanux_proto_shim.o
set -e
cd "$(dirname "$0")/.."
mkdir -p proto/build
LEAN_PREFIX=$(~/.elan/bin/lean --print-prefix 2>/dev/null || lean --print-prefix)
cc -O2 -fPIC -I"$LEAN_PREFIX/include" -c proto/c/leanux_proto_shim.c \
  -o proto/build/leanux_proto_shim.o
echo "built: proto/build/leanux_proto_shim.o"
