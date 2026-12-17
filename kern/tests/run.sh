#!/bin/sh
# KernCheck：編譯連結後執行 + readelf/strace 對照。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
sh kern/build.sh
lake build Kern
mkdir -p kern/build
# DWARF 測試 binary（-gdwarf-4 對齊解析器支援範圍）
cat > kern/build/dwarf_test.c <<'CEOF'
#include <stdio.h>
static int add(int a, int b) { return a + b; }
int main(void) { printf("%d\n", add(1, 2)); return 0; }
CEOF
cc -g -gdwarf-4 -O0 -o kern/build/dwarf_test kern/build/dwarf_test.c
# struct 解碼樣本程式（stat/statx/timespec/poll/writev/sockaddr*）
cc -O0 -o kern/build/struct_sample kern/tests/struct_sample.c
lake env lean -c kern/build/KernCheck.c kern/tests/KernCheck.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o kern/build/kerncheck \
  kern/build/KernCheck.c \
  .lake/build/ir/Kern/Elf.c \
  .lake/build/ir/Kern/StructDecode.c .lake/build/ir/Kern/Ptrace.c \
  kern/build/leanux_kern_shim.o
./kern/build/kerncheck kern/build/dwarf_test kern/build/struct_sample

echo "--- readelf 對照 /bin/true ---"
./kern/build/kerncheck elfdump /bin/true
readelf -h /bin/true | grep -E 'Class|Type|Machine'
readelf -d /bin/true | grep NEEDED
readelf -S /bin/true | grep -E '\.text|\.dynsym' | head -n 2
./kern/build/kerncheck elfdump /bin/true | grep -q 'machine=x86_64'
./kern/build/kerncheck elfdump /bin/true | grep -q 'needed=libc'
echo "PASS readelf 對照（machine/needed 一致）"

echo "--- strace 對照 /bin/echo ---"
./kern/build/kerncheck strace-names | grep -E '^(execve|write|exit_group)$' > kern/build/ours.txt
strace -e trace=execve,write,exit_group /bin/echo hello 2>&1 \
  | sed -n 's/^\([a-z_0-9]*\)(.*/\1/p' > kern/build/theirs.txt
echo "ours:   $(tr '\n' ' ' < kern/build/ours.txt)"
echo "theirs: $(tr '\n' ' ' < kern/build/theirs.txt)"
# 兩邊皆應為 execve write exit_group 序列
grep -qx execve kern/build/ours.txt
grep -qx write kern/build/ours.txt
grep -qx exit_group kern/build/ours.txt
diff kern/build/ours.txt kern/build/theirs.txt
echo "PASS strace 對照（syscall 序列一致）"

echo "--- strace struct 對照 struct_sample ---"
./kern/build/kerncheck strace-struct kern/build/struct_sample > kern/build/struct_ours.txt
strace -e trace=stat,newfstatat,statx,clock_gettime,nanosleep,gettimeofday,poll,writev,bind,connect,getsockname \
  kern/build/struct_sample > /dev/null 2> kern/build/struct_theirs.txt || true
for pat in 'st_mode=S_IFREG' 'sin_port=htons(18080)' 'sin6_port=htons(18081)' \
           'sun_path="/tmp/leanux-struct-test.sock"' 'revents=POLLIN' \
           'tv_nsec=1000000' 'iov_len=6'; do
  grep -qF "$pat" kern/build/struct_ours.txt
  grep -qF "$pat" kern/build/struct_theirs.txt
  echo "both have: $pat"
done
echo "PASS strace struct 對照（關鍵欄位兩邊一致）"
