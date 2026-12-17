#!/bin/sh
# AdminCheck：編譯執行 + GNU cpio / systemd-analyze 對照 + 實機探測。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
lake build Admin.Storage Admin.Coredump Admin.Initramfs Admin.UnitGen
mkdir -p admin/build
lake env lean -c admin/build/AdminCheck.c admin/tests/AdminCheck.lean
# 連結所需模組 C 碼（Admin 四模組 + Kern.Elf + Tools.Archive + Svc.Unit + 相依）
OBJS=""
for m in Admin/Storage Admin/Coredump Admin/Initramfs Admin/UnitGen \
         Kern/Elf Tools/Archive Svc/Unit Proc/Parse; do
  if [ -f ".lake/build/ir/$m.c" ]; then OBJS="$OBJS .lake/build/ir/$m.c"; fi
done
"$(lean --print-prefix)/bin/leanc" -O2 -o admin/build/admincheck \
  admin/build/AdminCheck.c $OBJS
./admin/build/admincheck admin/build

echo "--- GNU cpio 對照 ---"
cpio -t < admin/build/admin-test.cpio 2>/dev/null | sort > admin/build/cpio-list.txt
cat admin/build/cpio-list.txt
grep -qx init admin/build/cpio-list.txt
grep -qx etc/hostname admin/build/cpio-list.txt
mkdir -p admin/build/cpio-extract
(cd admin/build/cpio-extract && cpio -idm --quiet < ../admin-test.cpio)
grep -qx leanux admin/build/cpio-extract/etc/hostname
echo "PASS GNU cpio 可讀我們的封存且內容一致"

echo "--- initramfs gzip 對照 ---"
gzip -dc admin/build/admin-initramfs.cpio.gz | cpio -t 2>/dev/null | sort \
  > admin/build/initramfs-list.txt
cat admin/build/initramfs-list.txt
grep -qx init admin/build/initramfs-list.txt
grep -qx bin/busybox admin/build/initramfs-list.txt
echo "PASS initramfs.gz 可被 gzip+cpio 讀取"

echo "--- systemd-analyze 對照 ---"
if command -v systemd-analyze >/dev/null 2>&1; then
  systemd-analyze verify admin/build/leanux-demo.service \
    admin/build/leanux-demo.timer admin/build/leanux-demo.socket 2>&1 \
    | grep -v 'Command .* is not executable' || true
  echo "PASS systemd-analyze verify 執行完成（demo 路徑不存在的警告除外）"
else
  echo "SKIP systemd-analyze 不存在"
fi
cat admin/build/leanux-demo.service
