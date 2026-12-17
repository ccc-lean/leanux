#!/bin/sh
# UringCheck 執行方式（比照 net/tests/run.sh）：@[extern] 需編譯連結。
# 只編 Srv.Uring + uring shim，不依賴 lakefile 的 lean_lib Srv 接線。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
mkdir -p srv/build/Srv
cc -O2 -fPIC -Wall -I"$(lean --print-prefix)/include" \
  -c srv/c/leanux_uring_shim.c -o srv/build/leanux_uring_shim.o
export LEAN_PATH="$PWD/srv/build${LEAN_PATH:+:$LEAN_PATH}"
lean --root=srv -o srv/build/Srv/Uring.olean -c srv/build/Srv/Uring.c srv/Srv/Uring.lean
lean --root=srv -c srv/build/UringCheck.c srv/tests/UringCheck.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o srv/build/uringcheck \
  srv/build/UringCheck.c srv/build/Srv/Uring.c srv/build/leanux_uring_shim.o
./srv/build/uringcheck
