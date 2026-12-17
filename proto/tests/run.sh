#!/bin/sh
# ProtoCheck：編譯連結 + 純測試 + 本機 client 冒煙（python/dig）。
set -e
cd "$(dirname "$0")/../.."
export PATH="$HOME/.elan/bin:$PATH"
sh net/build.sh
lake build Proto.Dhcp Proto.Dns Proto.Ntp Proto.Tftp Proto.Syslog Proto.Mqtt
mkdir -p proto/build
lake env lean -c proto/build/ProtoCheck.c proto/tests/ProtoCheck.lean
"$(lean --print-prefix)/bin/leanc" -O2 -o proto/build/protocheck \
  proto/build/ProtoCheck.c \
  .lake/build/ir/Proto/Dhcp.c .lake/build/ir/Proto/Dns.c \
  .lake/build/ir/Proto/Ntp.c .lake/build/ir/Proto/Tftp.c \
  .lake/build/ir/Proto/Syslog.c .lake/build/ir/Proto/Mqtt.c \
  .lake/build/ir/Net/Socket.c net/build/leanux_net_shim.o
./proto/build/protocheck

python3 - <<'PYEOF'
import socket, struct, subprocess, time, os, sys
def start(args):
    p = subprocess.Popen(["./proto/build/protocheck"]+args)
    time.sleep(0.7); return p
def udp_client(port):
    s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.settimeout(3)
    s.connect(('127.0.0.1',port)); return s

# DHCP DISCOVER -> OFFER, REQUEST -> ACK
p=start(["serve-dhcp","15367","2"])
mac=bytes([0xaa,0xbb,0xcc,0xdd,0xee,0xff])
def dhcp(typ, extra=b""):
    pkt=struct.pack("!BBBBIHH",1,1,6,0,42,0,0x8000)+b"\0"*16+mac+b"\0"*10+b"\0"*64+b"\0"*128
    pkt+=struct.pack("!I",0x63825363)+bytes([53,1,typ])+extra+b"\xff"
    return pkt
s=udp_client(15367); s.send(dhcp(1)); r=s.recv(2048)
assert r[0]==2 and r[16:20]==socket.inet_aton("192.168.1.100"), r[:20]
print("PASS dhcp OFFER 192.168.1.100")
s.send(dhcp(3, bytes([50,4])+socket.inet_aton("192.168.1.100"))); r=s.recv(2048)
assert b"\x35\x01\x05" in r, "no ACK option"
print("PASS dhcp ACK")
p.wait(timeout=5)

# NTP
p=start(["serve-ntp","15368","1"])
s=udp_client(15368); s.send(bytes([0x23])+b"\0"*47); r=s.recv(2048)
assert len(r)==48 and r[0]&7==4 and r[1]==2, r[:4]
print("PASS ntp server reply mode4 stratum2")
p.wait(timeout=5)

# Syslog
p=start(["serve-syslog","15514","proto/build/syslog.log"])
s=udp_client(15514); s.send(b"<134>Dec 17 20:00:00 myhost myapp[1]: hello syslog")
p.wait(timeout=5)
assert "hello syslog" in open("proto/build/syslog.log").read()
print("PASS syslog landed to file")

# TFTP RRQ + WRQ
os.makedirs("proto/build/tftp-root",exist_ok=True)
open("proto/build/tftp-root/hello.txt","wb").write(b"hello tftp world"*100)
p=start(["serve-tftp","15369","proto/build/tftp-root"])
s=udp_client(15369); s.send(struct.pack("!H",1)+b"hello.txt\0octet\0")
data=b""; blk=1
while True:
    r,addr=s.recvfrom(2048)
    op,b=struct.unpack("!HH",r[:4]); assert op==3 and b==blk,(op,b)
    data+=r[4:]
    s.send(struct.pack("!HH",4,blk))
    if len(r[4:])<512: break
    blk+=1
assert data==b"hello tftp world"*100, len(data)
print("PASS tftp RRQ", len(data), "bytes")
s=udp_client(15369); s.send(struct.pack("!H",2)+b"up.bin\0octet\0")
r,addr=s.recvfrom(2048); assert struct.unpack("!HH",r[:4])==(4,0)
payload=b"x"*700
s.send(struct.pack("!HH",3,1)+payload[:512]); r=s.recv(2048)
s.send(struct.pack("!HH",3,2)+payload[512:]); r=s.recv(2048)
p.wait(timeout=5)
assert open("proto/build/tftp-root/up.bin","rb").read()==payload
print("PASS tftp WRQ 700 bytes")

# MQTT: subscriber + publisher via raw packets
p=start(["serve-mqtt","11883"])
def mqtt_str(x): return struct.pack("!H",len(x))+x.encode()
def connect(cid):
    body=mqtt_str("MQTT")+bytes([4,2])+struct.pack("!H",60)+mqtt_str(cid)
    return bytes([0x10,len(body)])+body
sub=socket.create_connection(('127.0.0.1',11883),timeout=3)
sub.send(connect("sub1")); assert sub.recv(4)==b"\x20\x02\x00\x00"
body=struct.pack("!H",1)+mqtt_str("sensors/+/temp")+b"\x00"
sub.send(bytes([0x82,len(body)])+body); r=sub.recv(16); assert r[0]==0x90, r
print("PASS mqtt CONNECT+SUBSCRIBE")
pub=socket.create_connection(('127.0.0.1',11883),timeout=3)
pub.send(connect("pub1")); assert pub.recv(4)==b"\x20\x02\x00\x00"
body=mqtt_str("sensors/kitchen/temp")+struct.pack("!H",7)+b"23.5"
pub.send(bytes([0x32,len(body)])+body)  # QoS1
r=pub.recv(4); assert r==b"\x40\x02\x00\x07", r
r=sub.recv(64); assert b"sensors/kitchen/temp" in r and b"23.5" in r, r
print("PASS mqtt PUBLISH QoS1 PUBACK + forwarded to subscriber")
sub.send(b"\xc0\x00"); assert sub.recv(2)==b"\xd0\x00"
print("PASS mqtt PING")
p.terminate(); p.wait(timeout=5)
PYEOF

# DNS via dig
./proto/build/protocheck serve-dns 15353 3 &
DNSPID=$!
sleep 0.7
dig @127.0.0.1 -p 15353 www.example.com A +short | grep -q '93.184.216.34'
echo "PASS dig A"
dig @127.0.0.1 -p 15353 alias.example.com A +short | grep -q '93.184.216.34'
echo "PASS dig CNAME chase"
dig @127.0.0.1 -p 15353 example.com TXT +short | grep -q 'hello-leanux'
echo "PASS dig TXT"
wait $DNSPID
# MQTT mosquitto 互通（若有安裝）
if command -v mosquitto_pub >/dev/null 2>&1; then
  ./proto/build/protocheck serve-mqtt 11884 & SRV=$!
  sleep 0.7
  mosquitto_sub -h 127.0.0.1 -p 11884 -t "sensors/#" -C 1 -W 5 > proto/build/mqtt-sub.out & SUB=$!
  sleep 0.7
  mosquitto_pub -h 127.0.0.1 -p 11884 -t sensors/kitchen/temp -m 23.5 -q 1
  wait $SUB
  grep -q '23.5' proto/build/mqtt-sub.out
  kill $SRV 2>/dev/null || true
  echo "PASS mosquitto_pub/sub interop"
fi
echo "ALL PASS"
