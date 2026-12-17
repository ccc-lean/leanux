#!/bin/sh
# SecurityCheck：編譯連結（static handler 需 Fs shim）後執行。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
lake build Web Srv
sh net/build.sh; sh fs/build.sh; sh srv/build.sh
mkdir -p tests/security/build
lake env lean -c tests/security/build/SecurityCheck.c tests/security/SecurityCheck.lean
IR=.lake/build/ir
"$(lean --print-prefix)/bin/leanc" -O2 -o tests/security/build/securitycheck \
  tests/security/build/SecurityCheck.c \
  $IR/Srv/Http.c $IR/Srv/Server.c $IR/Srv/Static.c $IR/Srv/Cache.c $IR/Srv/H2.c \
  $IR/Web/Core.c $IR/Web/Json.c $IR/Web/Template.c $IR/Web/Crypto.c \
  $IR/Tools/Hash.c \
  $IR/Net/Socket.c $IR/Net/Epoll.c $IR/Fs/Stat.c \
  net/build/leanux_net_shim.o fs/build/leanux_fs_shim.o \
  srv/build/leanux_srv_shim.o
timeout 120 ./tests/security/build/securitycheck
