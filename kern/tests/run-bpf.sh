#!/bin/sh
# BpfLoadCheck：編譯連結後執行（bytecode 組裝 + bpf 權限實測）。
# VM 預期 bpf() EPERM，測試把誠實回報視為 PASS；實機有權限走完整往返。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
sh kern/build-bpf.sh
lake build Kern.BpfLoad
mkdir -p kern/build
lake env lean -c kern/build/BpfLoadCheck.c kern/tests/BpfLoadCheck.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o kern/build/bpfloadcheck \
  kern/build/BpfLoadCheck.c \
  .lake/build/ir/Kern/BpfLoad.c \
  kern/build/leanux_bpf_shim.o
./kern/build/bpfloadcheck
