#!/bin/sh
# ShCheck 執行方式（比照 sys/tests/run.sh）：編譯成執行檔再跑。
# Sh.lean 含 top-level main（exe root 用），ShCheck import 時會重複宣告，
# 故先 sed 改名成副本 app/build/Sh.lean 再編譯 olean 供 import。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
sh app/build-sh.sh
mkdir -p app/build
sed 's/^def main /def mainUnused /' app/App/Sh.lean > app/build/Sh.lean
lake env lean -R app/build -o app/build/Sh.olean -c app/build/Sh.c app/build/Sh.lean
LEAN_PATH="app/build" lake env lean -c app/build/ShCheck.c app/tests/ShCheck.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o app/build/shcheck \
  app/build/ShCheck.c app/build/Sh.c app/build/leanux_sh_shim.o
./app/build/shcheck
# 冒煙測試：真正的 lean-sh 執行檔（stdin 腳本模式）
lake env lean -c app/build/ShMain.c app/App/Sh.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o app/build/lean-sh \
  app/build/ShMain.c app/build/leanux_sh_shim.o
echo 'echo smoke | tr a-z A-Z' | ./app/build/lean-sh
./app/build/lean-sh -c 'export X=ok; echo lean-sh-$X'
# bash 對照（同腳本 stdout + exit code）
sh app/tests/compare-bash.sh
