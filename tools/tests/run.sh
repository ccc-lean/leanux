#!/bin/sh
# tools 第三批 GNU 對照測試：leanux 子命令 vs coreutils/findutils/diffutils。
# 用法：sh tools/tests/run.sh（需先 lake build leanux）
set -u
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
B=.lake/build/bin/leanux
[ -x "$B" ] || lake build leanux >/dev/null
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
check() { # check 名稱 leanux輸出 gnu輸出
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); echo "PASS $1";
  else FAIL=$((FAIL+1)); echo "FAIL $1"; echo "  leanux: $2"; echo "  gnu:    $3"; fi
}

# find：建樹後排序比對（GNU 順序依目錄項）
mkdir -p "$TMP/tree/sub"
printf 'hello\n' > "$TMP/tree/a.txt"
printf 'x%.0s' $(seq 1 2000) > "$TMP/tree/sub/big.log"
printf 'y\n' > "$TMP/tree/sub/b.txt"
ln -s a.txt "$TMP/tree/link"
check "find -name" \
  "$($B find "$TMP/tree" -name '*.txt' | sort)" \
  "$(find "$TMP/tree" -name '*.txt' | sort)"
check "find -type d" \
  "$($B find "$TMP/tree" -type d | sort)" \
  "$(find "$TMP/tree" -type d | sort)"
check "find -type l" \
  "$($B find "$TMP/tree" -type l | sort)" \
  "$(find "$TMP/tree" -type l | sort)"
check "find -size +1k" \
  "$($B find "$TMP/tree" -type f -size +1k | sort)" \
  "$(find "$TMP/tree" -type f -size +1k | sort)"
touch -d '10 days ago' "$TMP/tree/a.txt"
check "find -mtime +5" \
  "$($B find "$TMP/tree" -type f -mtime +5 | sort)" \
  "$(find "$TMP/tree" -type f -mtime +5 | sort)"

# xargs
check "xargs -n2 echo" \
  "$(printf 'a b c d e\n' | $B xargs -n2 echo)" \
  "$(printf 'a b c d e\n' | xargs -n2 echo)"
check "xargs -I{}" \
  "$(printf 'x\ny\n' | $B xargs -I{} echo 'item={}')" \
  "$(printf 'x\ny\n' | xargs -I{} echo 'item={}')"

# tee
printf 'tee-data\n' | $B tee "$TMP/tee1" > "$TMP/tee-out"
check "tee stdout+file" "$(cat "$TMP/tee-out")/$(cat "$TMP/tee1")" "tee-data/tee-data"
printf 'more\n' | $B tee -a "$TMP/tee1" >/dev/null
check "tee -a append" "$(cat "$TMP/tee1")" "$(printf 'tee-data\nmore')"

# cut / tr / paste / seq
printf 'a:b:c\nd:e:f\nnodelim\n' > "$TMP/cut.txt"
check "cut -d: -f1,3" "$($B cut -d: -f1,3 "$TMP/cut.txt")" "$(cut -d: -f1,3 "$TMP/cut.txt")"
check "cut -c2-4" "$($B cut -c2-4 "$TMP/cut.txt")" "$(cut -c2-4 "$TMP/cut.txt")"
check "tr a-z A-Z" "$(printf 'hello\n' | $B tr a-z A-Z)" "$(printf 'hello\n' | tr a-z A-Z)"
check "tr -d" "$(printf 'hello\n' | $B tr -d aeiou)" "$(printf 'hello\n' | tr -d aeiou)"
check "tr -s" "$(printf 'aaabbb\n' | $B tr -s ab)" "$(printf 'aaabbb\n' | tr -s ab)"
printf 'a\nb\nc\n' > "$TMP/p1"; printf '1\n2\n' > "$TMP/p2"
check "paste" "$($B paste "$TMP/p1" "$TMP/p2")" "$(paste "$TMP/p1" "$TMP/p2")"
check "paste -s -d," "$($B paste -s -d, "$TMP/p1")" "$(paste -s -d, "$TMP/p1")"
check "seq 1 2 7" "$($B seq 1 2 7)" "$(seq 1 2 7)"
check "seq -s, 5" "$($B seq -s, 5)" "$(seq -s, 5)"
check "seq -w 8 10" "$($B seq -w 8 10)" "$(seq -w 8 10)"
check "seq 5 -1 1" "$($B seq 5 -1 1)" "$(seq 5 -1 1)"

# yes（--count 上限版）
check "yes --count 3" "$($B yes hi --count 3)" "$(printf 'hi\nhi\nhi')"

# env / printenv
check "printenv PATH" "$(PATH=/usr/bin $B printenv PATH)" "/usr/bin"
check "env assign+cmd" "$($B env FOO=bar printenv FOO)" "bar"
check "env list has FOO" "$($B env FOO=bar | grep '^FOO=')" "FOO=bar"
$B printenv LEANUX_NO_SUCH_VAR >/dev/null 2>&1; check "printenv missing exit" "$?" "1"

# date（UTC 對照）
check "date @0" "$($B date -d @0 '+%Y-%m-%d %H:%M:%S %a')" \
  "$(TZ=UTC date -d @0 '+%Y-%m-%d %H:%M:%S %a')"
check "date @1700000000" "$($B date -d @1700000000 '+%F %T %A %j')" \
  "$(TZ=UTC date -d @1700000000 '+%F %T %A %j')"

# stat
printf '12345' > "$TMP/stat.txt"; chmod 640 "$TMP/stat.txt"
check "stat -c %s" "$($B stat -c %s "$TMP/stat.txt")" "$(stat -c %s "$TMP/stat.txt")"
check "stat -c %A" "$($B stat -c %A "$TMP/stat.txt")" "$(stat -c %A "$TMP/stat.txt")"
check "stat -c %F" "$($B stat -c %F "$TMP/stat.txt")" "$(stat -c %F "$TMP/stat.txt")"

# file
printf '%%PDF-1.7\n' > "$TMP/x.pdf"
check "file pdf" "$($B file "$TMP/x.pdf" | cut -d' ' -f2-)" "PDF document"
check "file text" "$(printf 'hi\n' | $B file -)" "-: ASCII text"
check "file elf" "$($B file "$B" | grep -c 'ELF 64-bit LSB')" "1"

# md5sum / sha256sum
head -c 100000 /dev/urandom > "$TMP/rand.bin"
check "sha256sum file" "$($B sha256sum "$TMP/rand.bin")" "$(sha256sum "$TMP/rand.bin")"
check "md5sum file" "$($B md5sum "$TMP/rand.bin")" "$(md5sum "$TMP/rand.bin")"
check "sha256sum stdin" "$(printf 'abc' | $B sha256sum)" "$(printf 'abc' | sha256sum)"

# base64
check "base64 enc" "$($B base64 "$TMP/rand.bin")" "$(base64 "$TMP/rand.bin")"
check "base64 dec roundtrip" \
  "$($B base64 "$TMP/rand.bin" | $B base64 -d | sha256sum)" \
  "$(sha256sum < "$TMP/rand.bin")"

# hexdump -C（系統無 hexdump 時以 python 產生期望格式）
if command -v hexdump >/dev/null 2>&1; then
  check "hexdump -C" "$($B hexdump -C "$TMP/cut.txt")" "$(hexdump -C "$TMP/cut.txt")"
else
  EXPECT=$(python3 - "$TMP/cut.txt" <<'PYEOF'
import sys
data = open(sys.argv[1], 'rb').read()
for off in range(0, len(data), 16):
    chunk = data[off:off+16]
    hexpart = ' '.join(f'{b:02x}' for b in chunk).ljust(47)
    hexpart = hexpart[:23] + ' ' + hexpart[23:]
    asc = ''.join(chr(b) if 32 <= b < 127 else '.' for b in chunk)
    print(f'{off:08x}  {hexpart}  |{asc}|')
print(f'{len(data):08x}')
PYEOF
)
  check "hexdump -C (python ref)" "$($B hexdump -C "$TMP/cut.txt")" "$EXPECT"
fi

# diff / patch
printf '1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n' > "$TMP/d1"
printf '1\n2\nX\n4\n5\n6\n7\n8\nY\n10\n11\n' > "$TMP/d2"
$B diff -u --label a --label b "$TMP/d1" "$TMP/d2" > "$TMP/our.diff"; OUR_EXIT=$?
diff -u --label a --label b "$TMP/d1" "$TMP/d2" > "$TMP/gnu.diff"; GNU_EXIT=$?
check "diff -u output" "$(cat "$TMP/our.diff")" "$(cat "$TMP/gnu.diff")"
check "diff exit code" "$OUR_EXIT" "$GNU_EXIT"
$B diff "$TMP/d1" "$TMP/d1" >/dev/null; check "diff same exit" "$?" "0"
cp "$TMP/d1" "$TMP/d3"
$B patch "$TMP/d3" "$TMP/gnu.diff" >/dev/null
check "patch gnu diff" "$(cat "$TMP/d3")" "$(cat "$TMP/d2")"
cp "$TMP/d1" "$TMP/d4"
$B patch "$TMP/d4" < "$TMP/our.diff" >/dev/null
check "patch stdin" "$(cat "$TMP/d4")" "$(cat "$TMP/d2")"

# ---- 第四批（v0.9）GNU 對照 ----
printf 'foo123bar\nhello world\nABC-42\nno digits\n' > "$TMP/re.txt"
check "grep -E digits" "$($B grep -E '[0-9]+' "$TMP/re.txt")" "$(grep -E '[0-9]+' "$TMP/re.txt")"
check "grep -E anchor" "$($B grep -E '^[A-Z]+-[0-9]+$' "$TMP/re.txt")" "$(grep -E '^[A-Z]+-[0-9]+$' "$TMP/re.txt")"
check "grep -E alt" "$($B egrep 'foo|hello' "$TMP/re.txt")" "$(grep -E 'foo|hello' "$TMP/re.txt")"
check "grep -E class" "$($B grep -E '[[:upper:]]+' "$TMP/re.txt")" "$(grep -E '[[:upper:]]+' "$TMP/re.txt")"
check "grep -E rep" "$($B grep -E 'l{2}' "$TMP/re.txt")" "$(grep -E 'l{2}' "$TMP/re.txt")"
$B grep -E 'zzz' "$TMP/re.txt" >/dev/null; check "grep -E nomatch exit" "$?" "1"

printf 'foo foo\nbar\nfoo baz\n' > "$TMP/sed.txt"
check "sed s///g" "$($B sed 's/foo/qux/g' "$TMP/sed.txt")" "$(sed 's/foo/qux/g' "$TMP/sed.txt")"
check "sed s/// first" "$($B sed 's/foo/qux/' "$TMP/sed.txt")" "$(sed 's/foo/qux/' "$TMP/sed.txt")"
check "sed -n /re/p" "$($B sed -n '/bar/p' "$TMP/sed.txt")" "$(sed -n '/bar/p' "$TMP/sed.txt")"
check "sed 2d" "$($B sed '2d' "$TMP/sed.txt")" "$(sed '2d' "$TMP/sed.txt")"
check "sed range d" "$($B sed '1,2d' "$TMP/sed.txt")" "$(sed '1,2d' "$TMP/sed.txt")"
check "sed regex subst" "$($B sed 's/[0-9][0-9]*/<&>/' "$TMP/re.txt")" "$(sed -E 's/[0-9]+/<&>/' "$TMP/re.txt")"
check "sed multi" "$($B sed 's/foo/FOO/;2d' "$TMP/sed.txt")" "$(sed 's/foo/FOO/;2d' "$TMP/sed.txt")"

printf 'a b c\nx y\nerr here\n' > "$TMP/awk.txt"
check "awk print fields" "$($B awk '{print $2, $NF, NR}' "$TMP/awk.txt")" "$(awk '{print $2, $NF, NR}' "$TMP/awk.txt")"
check "awk pattern" "$($B awk '/err/ {print NR}' "$TMP/awk.txt")" "$(awk '/err/ {print NR}' "$TMP/awk.txt")"
printf 'a:1\nb:2\n' > "$TMP/awk2.txt"
check "awk -F eq" "$($B awk -F: '$1 == "a" {print $2}' "$TMP/awk2.txt")" "$(awk -F: '$1 == "a" {print $2}' "$TMP/awk2.txt")"

# tar 互通
mkdir -p "$TMP/tardir/sub"
printf 'hello tar\n' > "$TMP/tardir/a.txt"
printf 'nested\n' > "$TMP/tardir/sub/b.txt"
(cd "$TMP" && $OLDPWD/$B tar -cf out.tar tardir) 2>/dev/null || (cd "$TMP" && "$OLDPWD/$B" tar -cf out.tar tardir)
check "tar -tf vs gnu" "$(tar -tf "$TMP/out.tar" | sort)" "$($B tar -tf "$TMP/out.tar" | sort)"
mkdir -p "$TMP/tarx"
$B tar -xf "$TMP/out.tar" -C "$TMP/tarx"
check "tar extract content" "$(cat "$TMP/tarx/tardir/sub/b.txt")" "nested"
tar -cf "$TMP/gnu.tar" -C "$TMP" tardir
check "tar read gnu" "$($B tar -tf "$TMP/gnu.tar" | sort)" "$(tar -tf "$TMP/gnu.tar" | sort)"
mkdir -p "$TMP/tarx2"
$B tar -xf "$TMP/gnu.tar" -C "$TMP/tarx2"
check "tar extract gnu content" "$(cat "$TMP/tarx2/tardir/a.txt")" "hello tar"

# gzip 互通（壓縮 stored、解壓完整 inflate）
head -c 50000 /dev/urandom > "$TMP/gz.bin"
printf 'compressible %.0s' $(seq 1 5000) > "$TMP/gz.txt"
gzip -kf "$TMP/gz.txt"
check "gunzip gnu file" "$($B gunzip -c "$TMP/gz.txt.gz" | sha256sum)" "$(sha256sum < "$TMP/gz.txt")"
$B gzip -c "$TMP/gz.bin" > "$TMP/gz.bin.gz"
check "gzip ours gnu reads" "$(gzip -dc "$TMP/gz.bin.gz" | sha256sum)" "$(sha256sum < "$TMP/gz.bin")"
check "gzip roundtrip" "$($B gzip -c "$TMP/gz.txt" | $B gunzip -c | sha256sum)" "$(sha256sum < "$TMP/gz.txt")"
$B tar -czf "$TMP/out.tgz" -C "$TMP" tardir 2>/dev/null || (cd "$TMP" && "$OLDPWD/$B" tar -czf out.tgz tardir)
check "tar -czf gnu reads" "$(tar -tzf "$TMP/out.tgz" | sort)" "$($B tar -tf "$TMP/out.tgz" | sort)"

# curl/nc 本機 server（python http.server）
python3 -m http.server 18741 --directory "$TMP" >/dev/null 2>&1 &
SRVPID=$!
sleep 1
check "curl GET" "$($B curl -s http://127.0.0.1:18741/tardir/a.txt)" "hello tar"
check "curl -o" "$($B curl -s -o "$TMP/curl.out" http://127.0.0.1:18741/tardir/sub/b.txt; cat "$TMP/curl.out")" "nested"
kill $SRVPID 2>/dev/null
printf 'nc-data\n' | $B nc -l -p 18742 > "$TMP/nc.out" &
sleep 0.5
check "nc client" "$(printf 'ping\n' | $B nc 127.0.0.1 18742)" "nc-data"
sleep 0.5
check "nc server got" "$(cat "$TMP/nc.out")" "ping"

# ss/ip/journalctl/systemctl/crontab/watch 冒煙
check "ss has LISTEN or header" "$($B ss -l | head -n 1)" "State  Local Address:Port  Peer Address:Port"
check "ip link lo" "$($B ip link | grep -c 'lo:')" "1"
check "ip addr lo" "$($B ip addr | grep -c '127.0.0.1/8')" "1"
check "ip route default" "$($B ip route | grep -c '^default via')" "$(ip route | grep -c '^default via')"
check "journalctl -n 3 lines" "$($B journalctl -n 3 | wc -l)" "3"
check "systemctl is-system-running" "$($B systemctl is-system-running)" "$(systemctl is-system-running)"
check "crontab check" "$($B crontab --check '30 9 * * *' --next 0 | tail -n 1)" "next: 34200 (1970-01-01 09:30:00 Thu UTC)"
$B crontab --check '61 * * * *' >/dev/null 2>&1; check "crontab invalid exit" "$?" "1"
printf '# comment\n30 9 * * * echo hi\nbad line here\n' > "$TMP/cron.txt"
$B crontab "$TMP/cron.txt" >/dev/null 2>&1; check "crontab file bad exit" "$?" "1"
printf 'watchme\n' > "$TMP/watch.txt"
( sleep 0.3; printf 'changed\n' >> "$TMP/watch.txt" ) &
check "watch event" "$($B watch --timeout 2000 "$TMP/watch.txt" | grep -c MODIFY)" "1"


echo "$PASS/$((PASS+FAIL)) passed"
[ "$FAIL" -eq 0 ]
