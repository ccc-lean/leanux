#!/bin/sh
# PerfCheck 執行方式：編譯連結（extern shim）後跑探測測試。
# Kern 模組尚未進 lakefile 總入口（父層整合），手動編 olean + C，
# 比照 svc/tests/run-dbus.sh 模式。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
sh kern/build-perf.sh
mkdir -p kern/build/Kern
LP="kern/build:.lake/build/lib/lean:$(lean --print-prefix)/lib/lean"
LEAN_PATH="$LP" lean -R kern \
  -o kern/build/Kern/Perf.olean -c kern/build/Kern/Perf.c kern/Kern/Perf.lean
LEAN_PATH="$LP" lean -R kern \
  -o kern/build/Kern/Uevent.olean -c kern/build/Kern/Uevent.c kern/Kern/Uevent.lean
LEAN_PATH="$LP" lean -c kern/build/PerfCheck.c kern/tests/PerfCheck.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o kern/build/perfcheck \
  kern/build/PerfCheck.c kern/build/Kern/Perf.c kern/build/Kern/Uevent.c \
  kern/build/leanux_perf_shim.o

echo "--- 環境探測 ---"
echo "perf_event_paranoid: $(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null || echo '?')"
ls -l /dev/kvm 2>&1 || true
grep -E '^(Seccomp|CapEff):' /proc/self/status || true
echo "--- perf stat 對照（VM 核心無對應 linux-tools 時會失敗，誠實標示） ---"
perf stat -e cycles,instructions,cache-misses true 2>&1 | head -n 15 || true
echo "--- PerfCheck ---"
./kern/build/perfcheck
