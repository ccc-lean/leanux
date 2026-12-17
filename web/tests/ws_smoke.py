#!/usr/bin/env python3
"""WebSocket 冒煙：手寫 client（stdlib），兩連線驗證聊天室廣播。"""
import base64, hashlib, os, socket, struct, sys

port = int(sys.argv[1])

def connect():
    s = socket.create_connection(("127.0.0.1", port), timeout=5)
    key = base64.b64encode(os.urandom(16)).decode()
    s.sendall((f"GET /chat HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\n"
               f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\n"
               f"Sec-WebSocket-Version: 13\r\n\r\n").encode())
    resp = b""
    while b"\r\n\r\n" not in resp:
        chunk = s.recv(4096)
        if not chunk:
            raise SystemExit("handshake EOF")
        resp += chunk
    head, rest = resp.split(b"\r\n\r\n", 1)
    assert b"101" in head.split(b"\r\n")[0], head
    expect = base64.b64encode(hashlib.sha1(
        (key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
    assert expect.encode() in head, (expect, head)
    return s, rest

def send_text(s, text):
    data = text.encode()
    mask = os.urandom(4)
    header = bytes([0x81, 0x80 | len(data)]) if len(data) < 126 else \
        bytes([0x81, 0x80 | 126]) + struct.pack(">H", len(data))
    masked = bytes(b ^ mask[i % 4] for i, b in enumerate(data))
    s.sendall(header + mask + masked)

def recv_text(s, buf):
    while True:
        while len(buf) < 2:
            chunk = s.recv(4096)
            if not chunk:
                raise SystemExit("ws EOF")
            buf += chunk
        opcode = buf[0] & 0x0f
        length = buf[1] & 0x7f
        pos = 2
        if length == 126:
            while len(buf) < pos + 2:
                buf += s.recv(4096)
            length = struct.unpack(">H", buf[pos:pos+2])[0]
            pos += 2
        while len(buf) < pos + length:
            buf += s.recv(4096)
        payload = buf[pos:pos+length]
        buf = buf[pos+length:]
        if opcode == 1:
            return payload.decode(), buf
        if opcode == 8:
            raise SystemExit("ws closed by server")

a, bufa = connect()
b, bufb = connect()
send_text(a, "hello chat")
msg_b, bufb = recv_text(b, bufb)
assert "hello chat" in msg_b, msg_b
msg_a, bufa = recv_text(a, bufa)
assert "hello chat" in msg_a, msg_a
print("PASS websocket broadcast", msg_b)
a.close(); b.close()
