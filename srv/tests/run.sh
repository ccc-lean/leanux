#!/bin/sh
# HttpCheck 執行方式（比照 net/tests/run.sh）：@[extern] 需編譯連結。
# 主線把 lean_lib Srv + srvShimO 加進 lakefile 後可改走 lake build。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
sh net/build.sh
sh fs/build.sh
sh srv/build.sh
mkdir -p net/build/Net fs/build/Fs srv/build/Srv
export LEAN_PATH="$PWD/srv/build:$PWD/net/build:$PWD/fs/build${LEAN_PATH:+:$LEAN_PATH}"
for m in Socket Epoll; do
  lean --root=net -o "net/build/Net/$m.olean" -c "net/build/Net/$m.c" "net/Net/$m.lean"
done
lean --root=fs -o fs/build/Fs/Stat.olean -c fs/build/Fs/Stat.c fs/Fs/Stat.lean
for m in Http Server Static; do
  lean --root=srv -o "srv/build/Srv/$m.olean" -c "srv/build/Srv/$m.c" "srv/Srv/$m.lean"
done
lean --root=srv -c srv/build/HttpCheck.c srv/tests/HttpCheck.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o srv/build/httpcheck \
  srv/build/HttpCheck.c srv/build/Srv/*.c \
  net/build/Net/Socket.c net/build/Net/Epoll.c fs/build/Fs/Stat.c \
  net/build/leanux_net_shim.o fs/build/leanux_fs_shim.o srv/build/leanux_srv_shim.o
./srv/build/httpcheck

# 簡單 benchmark：python 併發 keep-alive 請求計 RPS（環境：VM 4 核）
echo "== benchmark =="
mkdir -p /tmp/leanux_srv_test
printf 'static hello\n' > /tmp/leanux_srv_test/hello.txt
./srv/build/httpcheck bench /tmp/leanux_srv_test > /tmp/leanux_srv_bench.log 2>&1 &
BENCH_PID=$!
trap 'kill $BENCH_PID 2>/dev/null || true' EXIT
sleep 1
PORT=$(sed -n 's/^PORT=//p' /tmp/leanux_srv_bench.log)
python3 - "$PORT" <<'PYEOF'
import socket, sys, threading, time
port = int(sys.argv[1])
def bench(path, conns, per_conn):
    done = [0]*conns
    def worker(i):
        s = socket.create_connection(("127.0.0.1", port))
        req = f"GET {path} HTTP/1.1\r\nHost: x\r\n\r\n".encode()
        buf = b""
        for _ in range(per_conn):
            s.sendall(req)
            while b"\r\n\r\n" not in buf:
                buf += s.recv(65536)
            head, buf = buf.split(b"\r\n\r\n", 1)
            cl = int([l for l in head.split(b"\r\n") if l.lower().startswith(b"content-length")][0].split(b":")[1])
            while len(buf) < cl:
                buf += s.recv(65536)
            buf = buf[cl:]
            done[i] += 1
        s.close()
    ts = [threading.Thread(target=worker, args=(i,)) for i in range(conns)]
    t0 = time.time()
    for t in ts: t.start()
    for t in ts: t.join()
    dt = time.time() - t0
    total = sum(done)
    print(f"{path}: {total} req, {conns} conns keep-alive, {dt:.2f}s, {total/dt:.0f} RPS")
bench("/hello", 16, 500)
bench("/static/hello.txt", 16, 500)
PYEOF
kill $BENCH_PID 2>/dev/null || true
trap - EXIT
