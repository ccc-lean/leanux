#!/bin/sh
# lean-top 測試：TopCheck 純函數/冒煙 + 編譯連結 exe 驗 runTop。
# App 已進 lakefile（lean_lib App，srcDir=app），直接用 lake 建的
# App.Top olean/IR（模組名 App.Top，符號 initialize_leanux_App_Top）。
# 舊版手動 setup.json name="Top" 與 import App.Top 不一致，smoke 連結
# undefined initialize_leanux_App_Top（CI run#2 失敗根因），已移除手動編譯。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
BUILD=$(mktemp -d)
trap 'rm -rf "$BUILD"' EXIT

lake build App leanux >/dev/null
sh sys/build.sh >/dev/null
sh tty/build.sh >/dev/null

# 1) 純函數 + 真實 /proc 渲染測試（不碰 extern，--run 可跑）
lake env lean --run app/tests/TopCheck.lean

# 2) 編譯連結 smoke exe：呼叫 runTopArgs，非 tty 應印一幀結束
cat > "$BUILD/Smoke.lean" <<'EOF'
import App.Top
def main (args : List String) : IO UInt32 := Top.runTopArgs args
EOF
lake env lean --root="$BUILD" -c "$BUILD/Smoke.c" "$BUILD/Smoke.lean"
leanc "$BUILD/Smoke.c" \
  .lake/build/ir/App/Top.c \
  .lake/build/ir/Proc.c .lake/build/ir/Proc/*.c \
  .lake/build/ir/Tty.c .lake/build/ir/Tty/*.c \
  .lake/build/ir/Sys.c .lake/build/ir/Sys/*.c \
  sys/build/leanux_sys_shim.o tty/build/leanux_tty_shim.o \
  -B/usr/lib/x86_64-linux-gnu/ -L/usr/lib/x86_64-linux-gnu \
  -lpthread -ldl -lm -o "$BUILD/top-smoke"

echo "---- runTop non-tty one frame (sort mem) ----"
"$BUILD/top-smoke" -n 1 --sort mem --rows 5
echo "---- runTop --help ----"
"$BUILD/top-smoke" --help
echo "run-top.sh OK"
