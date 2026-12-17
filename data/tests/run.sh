#!/bin/sh
# SqliteCheck：編譯連結 shim + -lsqlite3 後跑；再以 sqlite3 CLI 對照同一 db 檔。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
sh data/build.sh
lake build Data
mkdir -p data/build
lake env lean -c data/build/SqliteCheck.c data/tests/SqliteCheck.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o data/build/sqlitecheck \
  data/build/SqliteCheck.c \
  .lake/build/ir/Data.c .lake/build/ir/Data/Sqlite.c \
  data/build/leanux_sqlite_shim.o \
  -B/usr/lib/x86_64-linux-gnu/ -L/usr/lib/x86_64-linux-gnu -lsqlite3
echo "== :memory: =="
./data/build/sqlitecheck
echo "== 檔案 db + sqlite3 CLI 對照 =="
DB=data/build/check.db
rm -f "$DB"
./data/build/sqlitecheck "$DB"
COUNT=$(sqlite3 "$DB" "SELECT COUNT(*) FROM todo;")
[ "$COUNT" = "3" ] && echo "PASS sqlite3 CLI count=3"
TITLE=$(sqlite3 "$DB" "SELECT title FROM todo WHERE id=2;")
[ "$TITLE" = "買牛奶" ] && echo "PASS sqlite3 CLI title=$TITLE"
DONE=$(sqlite3 "$DB" "SELECT done FROM todo WHERE id=2;")
[ "$DONE" = "1" ] && echo "PASS sqlite3 CLI done=1"
echo "ALL PASS"
