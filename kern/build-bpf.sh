#!/bin/sh
# 建 eBPF shim → kern/build/leanux_bpf_shim.o（直接 bpf syscall，不依賴 libbpf）
set -e
cd "$(dirname "$0")/.."
mkdir -p kern/build
export PATH="$HOME/.elan/bin:$PATH"
cc -O2 -Wall -Wextra -I"$(lean --print-prefix)/include" \
  -c kern/c/leanux_bpf_shim.c -o kern/build/leanux_bpf_shim.o
echo "built: kern/build/leanux_bpf_shim.o"
