#!/bin/sh
# FuseCheck：編譯連結（extern 需原生碼）後執行；掛載需 /dev/fuse。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
sh kern/build-fuse.sh
mkdir -p kern/build/Kern
lean --root=kern -o kern/build/Kern/Fuse.olean -c kern/build/Kern/Fuse.c kern/Kern/Fuse.lean
LEAN_PATH="$PWD/kern/build" lean --root=kern -c kern/build/FuseCheck.c kern/tests/FuseCheck.lean
LEAN_PATH="$PWD/kern/build" lean --root=kern -c kern/build/FuseProc.c kern/examples/FuseProc.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o kern/build/fusecheck \
  kern/build/FuseCheck.c kern/build/Kern/Fuse.c \
  kern/build/leanux_fuse_shim.o -Wl,--allow-shlib-undefined /usr/lib/x86_64-linux-gnu/libfuse3.so
"$(lean --print-prefix)/bin/leanc" -O2 -o kern/build/fuseproc \
  kern/build/FuseProc.c kern/build/Kern/Fuse.c \
  kern/build/leanux_fuse_shim.o -Wl,--allow-shlib-undefined /usr/lib/x86_64-linux-gnu/libfuse3.so
./kern/build/fusecheck
./kern/build/fuseproc /tmp/leanux-fuse-mnt || true
