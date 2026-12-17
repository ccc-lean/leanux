#!/bin/sh
# TtyCheck：編譯成執行檔再跑（lean --run 直譯器找不到 @[extern] 原生實作）。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
sh tty/build.sh
mkdir -p tty/build/Tty
export LEAN_PATH="$(pwd)/tty/build:$(lake env printenv LEAN_PATH)"
for m in Ansi Widget Term; do
  lean -R tty -o "tty/build/Tty/$m.olean" -c "tty/build/Tty/$m.c" "tty/Tty/$m.lean"
done
lean -R tty -o tty/build/Tty.olean -c tty/build/Tty.c tty/Tty.lean
lean -R tty -c tty/build/TtyCheck.c tty/tests/TtyCheck.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o tty/build/ttycheck \
  tty/build/TtyCheck.c tty/build/Tty.c tty/build/Tty/*.c \
  tty/build/leanux_tty_shim.o
./tty/build/ttycheck
