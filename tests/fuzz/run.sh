#!/bin/sh
# FuzzCheck：固定 seed 解析器 fuzz（預設每解析器 10000 案例）。
# timeout 保護：無限迴圈/爆炸性迴圈視為失敗。
# stderr 另存並計數 PANIC（String.fromUTF8! 等不應被不可信輸入觸發；
# svc/tools 既有 panic 會在此現形，見 tests/fuzz/README.md）。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
SEED="${1:-20261217}"
CASES="${2:-10000}"
lake build Srv Web Svc Tools >/dev/null
mkdir -p tests/fuzz/build
set +e
timeout 900 lake env lean --run tests/fuzz/FuzzCheck.lean "$SEED" "$CASES" \
  2> tests/fuzz/build/stderr.log
CODE=$?
set -e
PANICS=$(grep -c '^PANIC' tests/fuzz/build/stderr.log || true)
echo "panic count (stderr): $PANICS"
if [ "$CODE" -ne 0 ]; then
  echo "FAIL: fuzz exit=$CODE（124=timeout）"
  exit 1
fi
