# serves a zone; Python's own query gets the A record, an unknown name gets NXDOMAIN
printf '$ORIGIN example.com.\n$TTL 300\n@ IN SOA ns1.example.com. admin.example.com. 1 3600 600 86400 300\n@ IN NS ns1.example.com.\nns1 IN A 192.0.2.53\nwww IN A 192.0.2.7\n' > zone
$OUT/bin/dns-server -z zone -p 18353 -b 127.0.0.1 >server.log 2>&1 & pid=$!
trap 'kill $pid; cat server.log' EXIT
sleep 1
python3 - <<'P'
import socket,struct
def q(n):
    s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);s.settimeout(5)
    s.sendto(struct.pack(">6H",7,0x100,1,0,0,0)+b"".join(bytes([len(l)])+l.encode() for l in n.split("."))+b"\0\0\1\0\1",("127.0.0.1",18353))
    return s.recv(4096)
r=q("www.example.com"); assert r[:2]==b"\0\7" and r[3]&15==0 and bytes([192,0,2,7]) in r, r
r=q("none.example.com"); assert r[3]&15==3, r
P
