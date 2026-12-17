#!/bin/sh
# NetCheck 執行方式（比照 sys/tests/run.sh）：@[extern] 需編譯連結。
# 用 lake build Net 的 .lake/build/ir 模組 C 碼 + net shim 連結。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
sh net/build.sh
lake build Net
mkdir -p net/build
lake env lean -c net/build/NetCheck.c net/tests/NetCheck.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o net/build/netcheck \
  net/build/NetCheck.c \
  .lake/build/ir/Net.c .lake/build/ir/Net/Socket.c \
  .lake/build/ir/Net/Epoll.c .lake/build/ir/Net/Netlink.c \
  net/build/leanux_net_shim.o
./net/build/netcheck

# v0.5 對照驗證：netlink dump vs iproute2
if command -v ip >/dev/null 2>&1; then
  ./net/build/netcheck dump > net/build/nl-dump.txt
  echo "--- netlink dump ---"; cat net/build/nl-dump.txt
  # 介面名集合一致（ip link 名稱去掉 @ifN 後綴）
  ip -o link | sed -n 's/^[0-9]*: \([^:@]*\).*/\1/p' | sort > net/build/ip-links.txt
  sed -n 's/^LINK [0-9]* \([^ ]*\).*/\1/p' net/build/nl-dump.txt | sort > net/build/nl-links.txt
  diff net/build/ip-links.txt net/build/nl-links.txt
  echo "PASS ip link 介面集合一致"
  # default gateway 一致
  ip_gw=$(ip route show default | sed -n 's/.*via \([^ ]*\).*/\1/p' | head -n 1)
  grep -q "ROUTE 2 dst=/0 gw=$ip_gw " net/build/nl-dump.txt
  echo "PASS ip route default gateway 一致 ($ip_gw)"
  # lo 位址一致
  ip -o addr show lo | grep -q '127.0.0.1/8'
  grep -q 'ADDR 2 .* 127.0.0.1/8' net/build/nl-dump.txt
  grep -q 'ADDR 10 .* ::1/128' net/build/nl-dump.txt
  echo "PASS ip addr lo 位址一致 (127.0.0.1/8, ::1/128)"
fi
