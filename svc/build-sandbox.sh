#!/bin/sh
# 建 sandbox shim → svc/build/leanux_sandbox_shim.o
set -e
cd "$(dirname "$0")/.."
mkdir -p svc/build
export PATH="$HOME/.elan/bin:$PATH"
cc -O2 -Wall -Wextra -I"$(lean --print-prefix)/include" -c svc/c/leanux_sandbox_shim.c -o svc/build/leanux_sandbox_shim.o
echo "built: svc/build/leanux_sandbox_shim.o"
