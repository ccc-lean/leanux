#!/bin/sh
# 建置 leanux .deb 套件（不安裝到系統）
# 產物：packaging/dist/leanux_<version>_<arch>.deb
set -e
cd "$(dirname "$0")/.."
export PATH="$HOME/.elan/bin:$PATH"

VERSION="$(sed -n 's/.*version := v!"\([^"]*\)".*/\1/p' lakefile.lean | head -n 1)"
[ -n "$VERSION" ] || VERSION="0.8.0"
ARCH="$(dpkg --print-architecture)"
PKG="leanux_${VERSION}_${ARCH}"
DIST="packaging/dist"
ROOT="$DIST/$PKG"

echo "== lake build leanux lean-sh (v$VERSION, $ARCH)"
lake build leanux lean-sh

rm -rf "$ROOT"
mkdir -p "$ROOT/DEBIAN" "$ROOT/usr/local/bin" "$ROOT/usr/share/doc/leanux"

install -m 0755 .lake/build/bin/leanux  "$ROOT/usr/local/bin/leanux"
install -m 0755 .lake/build/bin/lean-sh "$ROOT/usr/local/bin/lean-sh"
install -m 0644 README.md README.tw.md doc/roadmap.md "$ROOT/usr/share/doc/leanux/"
[ -f LICENSE ] && install -m 0644 LICENSE "$ROOT/usr/share/doc/leanux/copyright" || true

cat > "$ROOT/DEBIAN/control" <<CONTROL
Package: leanux
Version: $VERSION
Section: utils
Priority: optional
Architecture: $ARCH
Depends: libssl3, libc6
Maintainer: ccc-lean
Description: Lean-on-Linux toolkit
 System programming, coreutils-style tools, high-performance
 servers and a web framework, written in Lean 4.
 Includes leanux (multi-call CLI) and lean-sh (small shell).
CONTROL

mkdir -p "$DIST"
chmod 0755 "$ROOT" "$ROOT/DEBIAN" "$ROOT/usr" "$ROOT/usr/local" "$ROOT/usr/local/bin" "$ROOT/usr/share" "$ROOT/usr/share/doc" "$ROOT/usr/share/doc/leanux"
dpkg-deb --build --root-owner-group "$ROOT" "$DIST/$PKG.deb"
echo "== built $DIST/$PKG.deb"
dpkg-deb --info "$DIST/$PKG.deb"
dpkg-deb --contents "$DIST/$PKG.deb"
