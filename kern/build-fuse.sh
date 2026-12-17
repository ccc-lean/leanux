#!/bin/sh
# 建 FUSE shim -> kern/build/leanux_fuse_shim.o（需 libfuse3-dev）
set -e
cd "$(dirname "$0")"
export PATH="$HOME/.elan/bin:$PATH"
mkdir -p build
cc -O2 -fPIC -Wall -D_FILE_OFFSET_BITS=64 \
  -I"$(lean --print-prefix)/include" -I/usr/include/fuse3 \
  -c c/leanux_fuse_shim.c -o build/leanux_fuse_shim.o
echo "built: build/leanux_fuse_shim.o"
