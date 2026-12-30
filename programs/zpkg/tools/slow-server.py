#!/usr/bin/env python3
"""A server that never stops, but takes its time: each request must end all the same.

    python3 -I tools/slow-server.py ZPKG WORKDIR

ZPKG is best the one built with -Dtarget=x86_64-linux-none, which is how it runs on Zigix. A byte each
two seconds, in the head of the answer, in its body, or none at all; metadata has 60 seconds in all.
The three run at the same time. WORKDIR is new. Exit 1 if one took more than 65 seconds or succeeded.
"""
import os
import socket
import subprocess
import sys
import threading
import time

zpkg, work = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
HEAD = b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 9000\r\n"


def serve(kind, listener):
    while True:
        c, _ = listener.accept()
        try:
            c.recv(65536)
            if kind == "body":
                c.sendall(HEAD + b"\r\n")
            elif kind == "head":
                c.sendall(HEAD + b"X-Long: ")
            while True:
                time.sleep(2)
                if kind != "silent":
                    c.sendall(b"a")
        except OSError:
            pass


def client(kind, root_file, out):
    listener = socket.create_server(("127.0.0.1", 0))
    threading.Thread(target=serve, args=(kind, listener), daemon=True).start()
    root = os.path.join(work, kind)
    os.makedirs(os.path.join(root, "etc"))
    url = f"http://127.0.0.1:{listener.getsockname()[1]}"
    subprocess.run([zpkg, "--root", root, "--repo", url, "init", root_file], check=True)
    start = time.time()
    p = subprocess.run([zpkg, "--root", root, "--repo", url, "update"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=90)
    out[kind] = (time.time() - start, p.returncode, p.stdout.decode().strip())


def main():
    os.mkdir(work)
    tool = os.path.join(os.path.dirname(zpkg), "zpkg-repo")
    os.mkdir(f"{work}/keys")
    for role in ("root", "targets", "snapshot", "timestamp"):
        subprocess.run([tool, "keygen", f"{work}/keys/{role}.key"], check=True)
    with open(f"{work}/keys/THROWAWAY", "w"):
        pass
    subprocess.run([sys.executable, "-I", os.path.join(os.path.dirname(os.path.abspath(__file__)), "throwaway-root.py"), tool, f"{work}/repo", f"{work}/keys", "--", "--name", "test"], check=True)
    out = {}
    threads = [threading.Thread(target=client, args=(k, f"{work}/repo/metadata/1.root.json", out)) for k in ("silent", "head", "body")]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    bad = len(out) != 3
    for kind, (took, code, text) in out.items():
        bad = bad or took > 65 or code == 0
        print(f"{kind}: {took:.0f} s, exit {code}, {text!r}")
    return int(bad)


sys.exit(main())
