#!/bin/sh
# SysCheck 執行方式：lean --run 直譯器找不到 @[extern] 原生實作
# （--load-dynlib 亦然，它找 lp_ 符號），故編譯成執行檔再跑：
# lake build Sys 產生的 IR C 碼 + SysCheck.c + shim.o 以 leanc 連結。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
sh sys/build.sh
lake build Sys
lake env lean -c sys/build/SysCheck.c sys/tests/SysCheck.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o sys/build/syscheck \
  sys/build/SysCheck.c .lake/build/ir/Sys.c .lake/build/ir/Sys/*.c \
  sys/build/leanux_sys_shim.o
./sys/build/syscheck
