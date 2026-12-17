#!/bin/sh
# 建 perf shim → kern/build/leanux_perf_shim.o
set -e
cd "$(dirname "$0")/.."
mkdir -p kern/build
export PATH="$HOME/.elan/bin:$PATH"
cc -O2 -Wall -Wextra -I"$(lean --print-prefix)/include" \
  -c kern/c/leanux_perf_shim.c -o kern/build/leanux_perf_shim.o
echo "built: kern/build/leanux_perf_shim.o"
