# tcp-echo returns 40 KB to each of three clients
# os: linux
$OUT/bin/tcp-echo >log 2>&1 & pid=$!; trap 'kill $pid' EXIT; sleep 1
python3 - <<'P'
import socket,threading,os
def run(out):
    s=socket.create_connection(("127.0.0.1",8080),5); s.settimeout(5)
    for _ in range(20):
        d=os.urandom(2000); s.sendall(d); g=b""
        while len(g)<2000: g+=s.recv(4096)
        assert g==d
    out.append(1)
o=[]; t=[threading.Thread(target=run,args=(o,)) for _ in range(3)]; [x.start() for x in t]; [x.join() for x in t]; assert len(o)==3
P
