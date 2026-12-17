#!/bin/sh
# BpfCheck：合成樣本解析 + 實機探測（唯讀，不要求 bpftool 存在）
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
lake build App >/dev/null
lake env lean --run app/tests/BpfCheck.lean
