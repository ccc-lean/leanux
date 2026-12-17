#!/bin/sh
# 產生 release tarball + sha256 校驗檔（原始碼，排除 .lake/.git/build 產物）
# 產物：packaging/dist/leanux-<version>-src.tar.gz (+ .sha256)
set -e
cd "$(dirname "$0")/.."

VERSION="$(sed -n 's/.*version := v!"\([^"]*\)".*/\1/p' lakefile.lean | head -n 1)"
[ -n "$VERSION" ] || VERSION="0.8.0"
NAME="leanux-$VERSION-src"
DIST="packaging/dist"
mkdir -p "$DIST"
rm -f "$DIST/$NAME.tar.gz" "$DIST/$NAME.tar.gz.sha256"

# 用 git archive 取已追蹤檔案（自動排除 .lake/build 等未追蹤產物）；
# 工作區有未 commit 變更時改用 tar + exclude，確保內容與目前一致。
if git diff --quiet && git diff --cached --quiet; then
  git archive --format=tar.gz --prefix="$NAME/" -o "$DIST/$NAME.tar.gz" HEAD
else
  echo "note: working tree dirty, using tar with excludes"
  tar --exclude='./.git' --exclude='./.lake' --exclude='*/build' \
      --exclude='./packaging/dist' --exclude='*.olean' --exclude='*.ilean' \
      --transform "s,^\\./,$NAME/," \
      -czf "$DIST/$NAME.tar.gz" .
fi

(cd "$DIST" && sha256sum "$NAME.tar.gz" > "$NAME.tar.gz.sha256")
echo "== $DIST/$NAME.tar.gz"
cat "$DIST/$NAME.tar.gz.sha256"
tar -tzf "$DIST/$NAME.tar.gz" | head -n 20
echo "... ($(tar -tzf "$DIST/$NAME.tar.gz" | wc -l) entries)"
