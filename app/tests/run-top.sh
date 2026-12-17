#!/bin/sh
# lean-top 測試：TopCheck 純函數/冒煙（--run 直譯）+ 編譯連結 exe 驗 runTop。
# 為什麼要編譯版：Tty.Term 的 extern（isatty/raw mode）在 lean --run
# 直譯下找不到 native 實作，runTop 會直接報錯；編譯連結 tty/sys shim 後可跑。
# 主線把 app 加進 lakefile（lean_lib App）後，TopCheck 可直接
# lake env lean --run app/tests/TopCheck.lean，本腳本仍可用於驗 runTop。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
BUILD=$(mktemp -d)
trap 'rm -rf "$BUILD"' EXIT

# 建 leanux exe 以產生 .lake/build/ir 下各模組 C 碼與 shim object
lake build leanux >/dev/null
LEAN_PATH="$(lake env printenv LEAN_PATH)"
export LEAN_PATH="$BUILD:$LEAN_PATH"

# 1) Top 模組 olean（app 尚未進 lakefile，手動編譯到暫存目錄；
#    setup JSON 指定 package=leanux，使 C 符號前綴與 lake 建的模組一致）
cat > "$BUILD/Top.setup.json" <<'EOF'
{"plugins": [], "package": "leanux", "options": {}, "name": "Top",
 "isModule": false, "importArts": {}, "dynlibs": []}
EOF
lean -R app --setup="$BUILD/Top.setup.json" -o "$BUILD/Top.olean" app/App/Top.lean

# 2) 純函數 + 真實 /proc 渲染測試（不碰 extern，--run 可跑）
lean --run app/tests/TopCheck.lean

# 3) 編譯連結 smoke exe：呼叫 runTopArgs，非 tty 應印一幀結束
cat > "$BUILD/Smoke.lean" <<'EOF'
import App.Top
def main (args : List String) : IO UInt32 := Top.runTopArgs args
EOF
cat > "$BUILD/Smoke.setup.json" <<'EOF'
{"plugins": [], "package": "leanux", "options": {}, "name": "Smoke",
 "isModule": false, "importArts": {}, "dynlibs": []}
EOF
lean -R app --setup="$BUILD/Top.setup.json" -c "$BUILD/Top.c" app/App/Top.lean
lean -R "$BUILD" --setup="$BUILD/Smoke.setup.json" -c "$BUILD/Smoke.c" "$BUILD/Smoke.lean"
leanc "$BUILD"/Top.c "$BUILD"/Smoke.c \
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
