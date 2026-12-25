#!/usr/bin/env python3
"""Wire checks of zerve-bench: wire_probe.py PORT. One line per check."""
import socket, sys, time
port=int(sys.argv[1]); H=b"Host: x\r\n"
def talk(data, half=False, wait=1.0, gap=None):
    s=socket.create_connection(("127.0.0.1",port),timeout=wait)
    if gap:
        for p in data: s.sendall(p); time.sleep(gap)
    else: s.sendall(data)
    if half: s.shutdown(socket.SHUT_WR)
    out=b""
    try:
        while True:
            b=s.recv(65536)
            if not b: out+=b"<EOF>"; break
            out+=b
    except socket.timeout: pass
    except ConnectionError as e: out+=b"<RST>"
    s.close(); return out
def n(o): return o.count(b"HTTP/1.1 ")-o.count(b"HTTP/1.1 100 ")
def st(o): return o[9:12]
smug=b"GET /healthz HTTP/1.1\r\n"+H+b"\r\n"
def post(h,body=b""): return b"POST /healthz HTTP/1.1\r\n"+H+h+b"\r\n"+body
C=[
("chunked body is not a second request", lambda: n(talk(post(b"Transfer-Encoding: chunked\r\n",b"0\r\n\r\n"+smug)))==1),
("CL and TE together refused", lambda: st(talk(post(b"Content-Length: 5\r\nTransfer-Encoding: chunked\r\n",b"0\r\n\r\n"+smug)))==b"400"),
("two Content-Length refused", lambda: st(talk(post(b"Content-Length: 5\r\nContent-Length: 0\r\n",b"hello")))==b"400"),
("Content-Length +5 refused", lambda: st(talk(post(b"Content-Length: +5\r\n",b"hello")))==b"400"),
("Content-Length 1_0 refused", lambda: st(talk(post(b"Content-Length: 1_0\r\n",b"0123456789")))==b"400"),
("blank before colon refused", lambda: st(talk(post(b"Content-Length : 5\r\n",b"hello")))==b"400"),
("folded field refused", lambda: st(talk(post(b"X: a\r\n Content-Length: 5\r\n",b"hello")))==b"400"),
("bare LF in field refused", lambda: st(talk(post(b"X: a\nContent-Length: 5\r\n",b"hello")))==b"400"),
("missing Host refused", lambda: st(talk(b"GET /healthz HTTP/1.1\r\n\r\n"))==b"400"),
("extra word in request line refused", lambda: st(talk(b"GET /healthz x HTTP/1.1\r\n"+H+b"\r\n"))==b"400"),
("absolute form", lambda: st(talk(b"GET http://x/healthz HTTP/1.1\r\n"+H+b"\r\n"))==b"200"),
("HEAD has no content", lambda: talk(b"HEAD /healthz HTTP/1.1\r\n"+H+b"\r\n").endswith(b"\r\n\r\n")),
("Connection: TE, close closes", lambda: talk(b"GET /healthz HTTP/1.1\r\n"+H+b"Connection: TE, close\r\n\r\n").endswith(b"ok<EOF>")),
("half-closed client is answered", lambda: st(talk(smug,half=True))==b"200"),
("100 Continue", lambda: talk(post(b"Expect: 100-continue\r\nContent-Length: 5\r\n")).startswith(b"HTTP/1.1 100 ")),
("413 arrives whole though the body goes on", lambda: all(talk(post(b"Content-Length: 300000\r\n",b"z"*300000)).startswith(b"HTTP/1.1 413") for _ in range(20))),
("pipelined 3, octet by octet", lambda: n(talk([bytes([x]) for x in smug*3],gap=0.0005))==3),
("largest Content-Length", lambda: st(talk(post(b"Content-Length: 18446744073709551615\r\n")))==b"413"),
("still serving", lambda: st(talk(smug))==b"200"),
]
bad=0
for name,f in C:
    try: ok=f()
    except Exception as e: ok=False; name+=f"  [{type(e).__name__}]"
    bad+=not ok; print("ok  " if ok else "FAIL",name)
print(f"{len(C)-bad} of {len(C)}"); sys.exit(bad!=0)
