#!/bin/sh
# SatCheck：純 Lean（無 FFI），lake build Admin 後 --run。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
lake build Admin.Sat Admin.PkgSolve Admin.Security
lake env lean --run admin/tests/SatCheck.lean
# 對照子集：apt 模擬安裝 hello
apt-get -s install hello 2>/dev/null | grep -A2 'NEW packages' || true
