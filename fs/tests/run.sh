#!/bin/sh
# FsCheck 執行方式：比照 sys/tests/run.sh，編譯成執行檔再跑
# （lean --run 直譯器找不到 @[extern] 原生實作）。
# lakefile 尚未整合 Fs lib 前，Fs 模組在此獨立編譯（-R fs + LEAN_PATH）；
# 整合後可改為 lake build Fs + .lake/build/ir/Fs*.c。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
sh fs/build.sh
mkdir -p fs/build/Fs
export LEAN_PATH="$(pwd)/fs/build:$(lake env printenv LEAN_PATH)"
for m in Stat Watch Walk Xattr; do
  lean -R fs -o "fs/build/Fs/$m.olean" -c "fs/build/Fs/$m.c" "fs/Fs/$m.lean"
done
lean -R fs -o fs/build/Fs.olean -c fs/build/Fs.c fs/Fs.lean
lean -R fs -c fs/build/FsCheck.c fs/tests/FsCheck.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o fs/build/fscheck \
  fs/build/FsCheck.c fs/build/Fs.c fs/build/Fs/*.c \
  fs/build/leanux_fs_shim.o
rm -rf /tmp/leanux_fscheck
./fs/build/fscheck
