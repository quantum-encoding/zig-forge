#!/usr/bin/env python3
"""edge-proxy in front of real servers: does a request ever become two, or an answer another's?

  smuggle.py <edge-proxy> <seconds> [seed]     needs nginx, apache2, node, go, gunicorn, uvicorn, h11

Each server answers with the target it was asked for. After each request comes a clean one over
the same kept backend connection, whose answer has to be its own.
"""
import json, os, random, re, socket, subprocess, sys, tempfile, threading, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import requests as gen

B, SECONDS, SEED = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]) if len(sys.argv) > 3 else 1
D = tempfile.mkdtemp(); os.chmod(D, 0o755); PY = os.path.dirname(sys.executable)
w = lambda n, t: open(f"{D}/{n}", "w").write(t)
w("nginx.conf", f"daemon off; pid {D}/n.pid; error_log {D}/n.err; events {{}} http {{ access_log off; client_body_temp_path {D}/b; server {{ listen 127.0.0.1:7201; keepalive_requests 1000000; location / {{ return 200 \"T:$request_uri\"; }} }} }}")
w("apache.conf", f"ServerName a\nServerRoot {D}\nPidFile {D}/a.pid\nErrorLog {D}/a.err\nListen 127.0.0.1:7202\nLoadModule mpm_event_module /usr/lib/apache2/modules/mod_mpm_event.so\nLoadModule authz_core_module /usr/lib/apache2/modules/mod_authz_core.so\nLoadModule rewrite_module /usr/lib/apache2/modules/mod_rewrite.so\nMaxKeepAliveRequests 0\nKeepAliveTimeout 60\nRewriteEngine On\nRewriteRule ^(.*)$ http://t/T:$1 [R=302,L]\n")
w("a.js", "require('http').createServer({keepAliveTimeout:60000},(q,s)=>{let n=0;q.on('data',d=>n+=d.length);q.on('end',()=>{s.end('T:'+q.url+' '+n)})}).listen(7203,'127.0.0.1')")
w("a.go", 'package main\nimport ("fmt";"io";"net/http")\nfunc main(){http.ListenAndServe("127.0.0.1:7204",http.HandlerFunc(func(w http.ResponseWriter,r *http.Request){b,_:=io.ReadAll(r.Body);fmt.Fprintf(w,"T:%s %d",r.RequestURI,len(b))}))}')
w("app.py", """
def wsgi(e, start):
    b = e['wsgi.input'].read(); t = ('T:' + e['RAW_URI'] + ' %d' % len(b)).encode()
    start('200 OK', [('Content-Length', str(len(t)))]); return [t]
async def asgi(scope, receive, send):
    if scope['type'] != 'http': return
    n = 0
    while True:
        m = await receive(); n += len(m.get('body', b''))
        if not m.get('more_body'): break
    q = scope['query_string']; t = b'T:' + scope['raw_path'] + (b'?' + q if q else b'') + b' %d' % n
    await send({'type': 'http.response.start', 'status': 200, 'headers': [(b'content-length', b'%d' % len(t))]})
    await send({'type': 'http.response.body', 'body': t})
""")
log = open(f"{D}/log", "w"); run = lambda *a, **k: subprocess.Popen(a, stdout=log, stderr=log, cwd=D, **k)
subprocess.run(["go", "build", "-o", f"{D}/a", f"{D}/a.go"], check=True, env=os.environ | {"GOFLAGS": "-mod=mod", "GO111MODULE": "off"})
SERVERS = {"nginx": 7201, "apache": 7202, "node": 7203, "go": 7204, "gunicorn": 7205, "uvicorn h11": 7206, "uvicorn httptools": 7207}
ps = [run("/usr/sbin/nginx", "-c", f"{D}/nginx.conf"), run("/usr/sbin/apache2", "-X", "-f", f"{D}/apache.conf"), run("node", "a.js"), run(f"{D}/a"),
      run(f"{PY}/gunicorn", "-b", "127.0.0.1:7205", "-k", "gthread", "--threads", "8", "--keep-alive", "60", "app:wsgi"),
      run(f"{PY}/uvicorn", "--port", "7206", "--http", "h11", "--timeout-keep-alive", "60", "--no-access-log", "app:asgi"),
      run(f"{PY}/uvicorn", "--port", "7207", "--http", "httptools", "--timeout-keep-alive", "60", "--no-access-log", "app:asgi")]
stats, bad = {}, []


def proxy(i, port):
    w(f"p{i}.json", json.dumps({"listen": {"addr": "127.0.0.1", "port": 7300 + i}, "backends": {"a": [{"host": "127.0.0.1", "port": port}]}, "routes": [{"path": "/", "backend": "a"}, {"path": "*", "backend": "a"}]}))
    return run(B, "-c", f"{D}/p{i}.json")


def ask(port, wire):
    s = socket.create_connection(("127.0.0.1", port)); s.settimeout(10); out = b""
    try:
        s.sendall(wire); s.shutdown(socket.SHUT_WR)
        while (d := s.recv(65536)): out += d
    except ConnectionError: pass
    finally: s.close()
    return out


def attack(i, name):
    r = random.Random(SEED * 100 + i); n = taken = 0; end = time.time() + SECONDS
    while time.time() < end and len(bad) < 10:
        n += 1; wire = gen.make(r, n)
        try: a = ask(7300 + i, wire); p = ask(7300 + i, b"GET /probe%d HTTP/1.1\r\nHost: a\r\n\r\n" % n)
        except OSError as e: bad.append((name, repr(e), wire)); break
        while a.startswith(b"HTTP/1.1 100"): a = a.split(b"\r\n\r\n", 1)[1]
        taken += b"T:" in a
        if b"T:/smuggled" in a or len(re.findall(rb"HTTP/1\.[01] \d\d\d ", a)) > 1 or (b"T:/x%d" % n not in a and b"T:/x" in a and b"/x%d" % n in wire): bad.append((name, "answer", wire, a))
        if b"T:/probe%d" % n not in p or b"T:/smuggled" in p: bad.append((name, "probe", wire, a, p))
    stats[name] = (n, taken)


try:
    for i, (name, port) in enumerate(SERVERS.items()):
        for _ in range(200):
            try: socket.create_connection(("127.0.0.1", port)).close(); break
            except OSError: time.sleep(.05)
        else: sys.exit(f"{name} did not start: {open(f'{D}/log').read()[-900:]}")
        ps.append(proxy(i, port))
    time.sleep(.5)
    ts = [threading.Thread(target=attack, args=(i, n)) for i, n in enumerate(SERVERS)]
    for t in ts: t.start()
    for t in ts: t.join()
finally:
    for p in ps: p.terminate()
for name, (n, taken) in stats.items(): print(f"{name}: {n} requests, {taken} reached it, each with one of its own after it")
for b in bad: print("WRONG", *b, sep="\n  ")
sys.exit(bool(bad) or len(stats) < len(SERVERS))
